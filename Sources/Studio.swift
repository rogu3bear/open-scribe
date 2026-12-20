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
    var work = ""
    var busy: Bool { !work.isEmpty }
    var recording = false
    var quitting = false
    var savingAudio = false
    var starting = false
    var locked: Bool { busy || recording || starting }
    var meter = [Float](repeating: 0, count: 100)
    var elapsed = 0.0
    var macStatus = ""
    var receivingMacAudio = false
    var language = UserDefaults.standard.string(forKey: "language") ?? "en-US" {
        didSet { UserDefaults.standard.set(language, forKey: "language") }
    }
    var languages = [String]()
    var installed = Set<String>()
    var people = 0
    var source: AudioSource = .automatic
    var microphones = Microphones(system: nil, builtIn: nil)
    var useSystemMic = false
    var input: Microphones.Input? { microphones.selected(useSystem: useSystemMic) }

    func refreshInputs() {
        guard !locked else { return }
        let available = Microphones.current()
        if available != microphones { microphones = available }
    }
    var liveText = ""
    var receivingMic = false
    var micReady = false
    var editing = false
    var title = ""
    var canCancel = false
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var session: Capture?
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
        find = ""
        notesPage = false
        speakerFilter = nil
    }

    func save(_ meeting: Meeting) throws {
        try library.save(meeting)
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
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = Meeting(title: name.isEmpty ? "Meeting · " + Date().formatted(date: .abbreviated, time: .shortened) : name,
                        source: "microphone.caf", language: language, automaticMix: source == .automatic)
        search = ""
        select(m.id)
        starting = true
        elapsed = 0
        meter = Array(repeating: 0, count: 100)
        macStatus = ""
        receivingMacAudio = false
        receivingMic = false
        micReady = false
        liveText = ""
        issue = nil
        let capture = Capture()
        session = capture
        Task { [self] in
            do {
                try save(m)
                try await capture.start(in: library.folder(m), source: source, input: input, language: m.language) { [weak self] text in
                    Task { @MainActor in
                        if self?.selectedID == m.id, self?.recording == true { self?.liveText = text }
                    }
                } warning: { [weak self] message in
                    Task { @MainActor in
                        if self?.selectedID == m.id { self?.macStatus = message }
                    }
                }
                starting = false
                recording = true
                title = ""
            } catch {
                _ = await capture.stop()
                starting = false
                session = nil
                // Only discard an empty setup folder, never a started recording.
                if !["microphone.caf", "mac.caf"].contains(where: { FileManager.default.fileExists(atPath: library.file(m, $0).path) }) {
                    try? FileManager.default.trashItem(at: library.folder(m), resultingItemURL: nil)
                    meetings.removeAll { $0.id == m.id }
                    select(meetings.first?.id)
                }
                issue = error.localizedDescription
            }
        }
    }

    func stop(interrupted: Bool = false) {
        guard recording, let capture = session, var m = selected else { return }
        recording = false
        liveText = ""
        savingAudio = true
        work = "Saving audio…"
        Task {
            let receivedMic = capture.status.ready
            let saved = await capture.stop()
            session = nil
            m.duration = elapsed
            var warnings = [String]()
            if !saved.mic && saved.mac { m.source = "mac.caf" }
            if interrupted || !saved.mic { warnings.append("Microphone recording was interrupted. Check the input before recording again.") }
            else if !receivedMic { warnings.append("No signal reached the microphone. Check the input and mute setting.") }
            if !macStatus.isEmpty { warnings.append(saved.mac ? "Mac audio was interrupted." : "Mac audio was unavailable.") }
            else if source != .microphone && !saved.mac { warnings.append("No Mac audio was received.") }
            m.warning = warnings.joined(separator: " ")
            do { try save(m) } catch { issue = error.localizedDescription }
            work = ""
            savingAudio = false
            if quitting {
                NSApp.reply(toApplicationShouldTerminate: true)
                return
            }
            process()
        }
    }

    func tick() {
        if recording, let session {
            guard session.isRecording else { stop(interrupted: true); return }
            elapsed = session.duration
            let signal = session.status
            micReady = signal.ready
            receivingMic = signal.mic > 0
            receivingMacAudio = signal.mac > 0
            meter.removeFirst()
            meter.append(max(signal.mic, signal.mac))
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
        let m = Meeting(title: url.deletingPathExtension().lastPathComponent,
                        source: "original." + url.pathExtension.lowercased(), language: language)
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
        canCancel = true
        let report: @Sendable (String) -> Void = { [weak self] message in
            Task { @MainActor in
                if let self, self.jobID == token && self.canCancel { self.work = message }
            }
        }
        let count = people
        let locale = language
        job = Task {
            defer { work = ""; canCancel = false; job = nil }
            do {
                var m = original
                if notesOnly {
                    m.notes = try await Intelligence.notes(m, progress: report)
                } else {
                    var map = SourceMap()
                    // Rebuild the source map from the original channels, even
                    // when the cached mono playback file is available.
                    if FileManager.default.fileExists(atPath: library.file(m, m.source).path) {
                        (m, map) = try await Audio.render(m, library: library)
                        if original.turns.isEmpty { try save(m) }
                    }
                    let url = library.speech(m)
                    report("Transcribing on this Mac…")
                    let phrases = try await Intelligence.phrases(audio: url, language: locale, sources: map, progress: report)
                    try Task.checkCancellation()
                    let models = self.models
                    do {
                        m.turns = try await Self.assign(phrases, count, url, models, map, report)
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
                if !notesOnly { try library.archiveTranscript(original) }
                try save(m)
            } catch {
                if !Task.isCancelled {
                    issue = notesOnly ? "Apple Intelligence could not write notes. The transcript is saved. Try again later. " + error.localizedDescription : error.localizedDescription
                }
            }
        }
    }

    @concurrent static func assign(_ phrases: [Phrase], _ count: Int, _ url: URL, _ models: URL, _ map: SourceMap,
                                   _ progress: @escaping @Sendable (String) -> Void) async throws -> [Turn] {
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
        panel.nameFieldStringValue = m.title.replacingOccurrences(of: "/", with: "-") + "." + format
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
