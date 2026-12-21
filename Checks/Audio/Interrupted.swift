import AVFoundation

// A separate test process owns the real file writers. Terminate that child
// before Stop, close, deinit or any application termination handler can run.
@MainActor enum Interrupted {
    static func writer(_ root: URL) async throws {
        let s = try await Session(root)
        for tick in 0..<64 { s.send(tick, mic: s.first) }
        let draft = s.studio.library.file(s.meeting, "recording.json")
        try await s.wait {
            guard let data = try? Data(contentsOf: draft),
                  let state = try? JSONDecoder().decode(RecordingProgress.self, from: data) else { return false }
            return state.microphoneFrames == 240000 && state.macFrames == 240000
        }
        try s.meeting.id.uuidString.write(to: root.appending(path: "ready"), atomically: true, encoding: .utf8)
        withExtendedLifetime(s) {
            _ = FileHandle.standardInput.readData(ofLength: 1)
            raise(SIGKILL)
        }
    }

    static func run(_ root: URL) async throws {
        let sandbox = root.appending(path: "abrupt")
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let ready = sandbox.appending(path: "ready")
        let pipe = Pipe()
        let child = Process()
        child.executableURL = URL(filePath: CommandLine.arguments[0])
        child.arguments = [sandbox.path, "--abrupt-writer"]
        child.standardInput = pipe
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let deadline = ContinuousClock.now + .seconds(15)
        while !FileManager.default.fileExists(atPath: ready.path) {
            guard child.isRunning, ContinuousClock.now < deadline else { throw Problem("Writer startup timeout.") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let name = try String(contentsOf: ready, encoding: .utf8)
        let library = Library(root: sandbox.appending(path: name))
        let active = try library.load()
        try pipe.fileHandleForWriting.close()
        while child.isRunning {
            guard ContinuousClock.now < deadline else { throw Problem("Writer exit timeout.") }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard child.terminationReason == .uncaughtSignal, child.terminationStatus == SIGKILL else {
            throw Problem("Writer did not die abruptly.")
        }
        let dir = library.root.appending(path: name)
        let files = ["microphone.caf", "mac.caf"].map { dir.appending(path: $0) }
        let originals = try files.map { try Data(contentsOf: $0) }
        for (url, bytes) in zip(files, originals) {
            let file = try? AVAudioFile(forReading: url)
            let pos = bytes.range(of: Data("data".utf8))?.upperBound ?? 0
            print("ABRUPT", url.lastPathComponent, "bytes", bytes.count, "frames", file?.length ?? -1,
                  "data offset", pos+12, "size field", Array(bytes[pos..<pos+8]))
        }
        let studio = Studio(library: library)
        print("REOPEN", "visible while recording", active.meetings.count, "duration", studio.selected?.duration ?? -1)
        guard active.meetings.isEmpty, active.unreadable == 0, let m = studio.selected,
              !studio.recording, m.duration == 6.4, m.hasMacAudio == true else {
            throw Problem("An active session was exposed or the interrupted meeting lost its playable duration.")
        }
        studio.seek(5)
        let seekDeadline = ContinuousClock.now + .seconds(10)
        while studio.busy && ContinuousClock.now < seekDeadline { try await Task.sleep(for: .milliseconds(10)) }
        guard !studio.busy, studio.issue == nil, studio.playhead == 5, !studio.playing,
              library.hasListeningMix(m), library.speech(m) == files[0] else {
            throw Problem("Recovered seek before transcription failed.")
        }
        studio.stopPlayback()
        let (readyMeeting, _) = try await Audio.render(m, library: library)
        let audio = try RecoveryCheck.read(library.audio(m))
        let speech = try AudioQuality.samples(library.speech(m))
        guard audio.count == 307200, speech.count == 102400, readyMeeting.duration == 6.4,
              AudioQuality.amplitude(audio, 48000, 400, 6, 6.4) > 0.05,
              AudioQuality.amplitude(audio, 48000, 1000, 6, 6.4) > 0.05,
              try files.map({ try Data(contentsOf: $0) }) == originals else {
            throw Problem("Interrupted playback, speech or originals changed.")
        }
        studio.update {
            $0.title = "Typed name"
            $0.personalNotes = "Preserve these notes"
            $0.turns = [Turn(start: 1, end: 2, voice: 1, text: "Corrected", original: "Raw")]
            $0.names = [1: "Reviewer"]
        }
        let doc = dir.appending(path: "meeting.json")
        let edited = try Data(contentsOf: doc)
        let again = try library.load()
        guard again.meetings.count == 1, again.meetings[0].turns.first?.text == "Corrected",
              again.meetings[0].title == "Typed name", again.meetings[0].personalNotes == "Preserve these notes",
              again.meetings[0].names[1] == "Reviewer", try Data(contentsOf: doc) == edited else {
            throw Problem("Repeated recovery overwrote the current document.")
        }
        print("ABRUPT RECOVERY PASSED · active excluded · 5 s checkpoint · 307200 frames · playback, speech and edits")
        try orphans(root, mic: originals[0])
        try await failedStop(root)
        try await damage(root, tracks: originals)
    }

    private static func damage(_ root: URL, tracks: [Data]) async throws {
        let mic = tracks[0], mac = tracks[1], bad = Data("damaged".utf8)
        let shortened = Data(mic.dropLast(3 * 48000 * 4 + 1))
        var declared = shortened
        let field = mic.range(of: Data("data".utf8))!.upperBound
        withUnsafeBytes(of: Int64(307200 * 4 + 4).bigEndian) { declared.replaceSubrange(field..<field+8, with: $0) }
        for (name, primary, remote, source, frames) in [
            ("mic", mic, bad, "microphone.caf", 307200),
            ("mac", bad, mac, "mac.caf", 307200),
            ("short", shortened, bad, "microphone.caf", 163199),
            ("truncated", declared, bad, "microphone.caf", 163199),
            ("uneven", shortened, mac, "microphone.caf", 307200),
            ("unreadable", bad, bad, "", 0)
        ] {
            let library = Library(root: root.appending(path: name))
            let m = Meeting.recording(title: "My example", language: "en-US", automaticMix: true)
            let folder = library.folder(m)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let progress = RecordingProgress(meeting: m, requestedMac: true, microphoneFrames: 240000, macFrames: 240000)
            try JSONEncoder().encode(progress).write(to: library.file(m, "recording.json"))
            let a = library.file(m, "microphone.caf"), b = library.file(m, "mac.caf")
            try primary.write(to: a)
            try remote.write(to: b)
            let result = try library.load()
            if frames == 0 {
                guard result.unreadable == 1, result.meetings.isEmpty,
                      !FileManager.default.fileExists(atPath: library.file(m, "meeting.json").path) else {
                    throw Problem("Unusable tracks were presented as a recording.")
                }
            } else {
                guard let recovered = result.meetings.first, recovered.source == source,
                      recovered.hasMacAudio == (remote == mac), recovered.title == m.title,
                      recovered.duration == Double(frames)/48000, recovered.gaps?.count == 1 else {
                    throw Problem("Incorrect recovery source or length for \(name), duration \(result.meetings.first?.duration ?? -1).")
                }
                let (ready, _) = try await Audio.render(recovered, library: library)
                _ = try await Audio.render(recovered, library: library, listeningOnly: true)
                guard ready.duration == recovered.duration,
                      try RecoveryCheck.read(library.audio(ready)).count == frames,
                      try AudioQuality.samples(library.speech(ready)).count == (frames+2)/3 else {
                    throw Problem("Recovered render mismatch for \(name).")
                }
            }
            guard try Data(contentsOf: a) == primary, try Data(contentsOf: b) == remote else {
                throw Problem("Modified a damaged source.")
            }
            print("DAMAGE", name, "playable frames", frames)
        }
    }

    private static func orphans(_ root: URL, mic: Data) throws {
        let library = Library(root: root.appending(path: "Orphans"))
        let fm = FileManager.default
        func folder() throws -> URL {
            let url = library.root.appending(path: UUID().uuidString)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let lonely = try folder()
        try mic.write(to: lonely.appending(path: "microphone.caf"))
        let link = try folder()
        try fm.createSymbolicLink(at: link.appending(path: "microphone.caf"),
                                  withDestinationURL: lonely.appending(path: "microphone.caf"))
        let broken = try folder()
        try mic.write(to: broken.appending(path: "microphone.caf"))
        let bad = broken.appending(path: "meeting.json")
        try Data("invalid".utf8).write(to: bad)
        let interrupted = try folder()
        try mic.write(to: interrupted.appending(path: "microphone.caf"))
        let draft = interrupted.appending(path: "recording.json")
        try Data("partial".utf8).write(to: draft)
        let legacy = Meeting(title: "Legacy", source: "microphone.caf", language: "en-US")
        try library.save(legacy)
        try mic.write(to: library.file(legacy, legacy.source))
        let doc = library.file(legacy, "meeting.json")
        let before = try Data(contentsOf: doc)
        for _ in 0..<2 {
            let snapshot = try library.load()
            guard snapshot.unreadable == 3, snapshot.meetings.count == 2,
                  snapshot.meetings.contains(where: { $0.id.uuidString == lonely.lastPathComponent && $0.duration == 6.4 }),
                  try Data(contentsOf: doc) == before, try Data(contentsOf: bad) == Data("invalid".utf8),
                  try Data(contentsOf: draft) == Data("partial".utf8),
                  !fm.fileExists(atPath: interrupted.appending(path: "meeting.json").path),
                  !fm.fileExists(atPath: link.appending(path: "meeting.json").path) else {
                throw Problem("Orphan handling changed a legacy, redirected or unreadable meeting.")
            }
        }
        print("ORPHANS PASSED · bare track · legacy and damaged documents intact · redirected track ignored")
    }

    private static func failedStop(_ root: URL) async throws {
        for conflict in [false, true] {
            let s = try await Session(root)
            let library = s.studio.library
            let document = library.file(s.meeting, "meeting.json")
            s.send(0, mic: s.first)
            var competing = s.meeting
            competing.title = "Another saved edit"
            if conflict { try library.save(competing) }
            else { try FileManager.default.createDirectory(at: document, withIntermediateDirectories: false) }
            if conflict {
                var replied = false
                guard s.studio.requestQuit(reply: { replied = true }) == .terminateLater else { throw Problem("Early Quit.") }
                try await s.wait { replied }
            } else {
                s.studio.stop()
                try await s.wait { !s.studio.locked }
            }
            if !conflict { try FileManager.default.removeItem(at: document) }
            s.studio.update { $0.title = "Stale edit" }
            let reopened = try library.load()
            guard s.studio.issue != nil, s.studio.selected == nil, reopened.meetings.count == 1,
                  conflict ? reopened.meetings[0].title == competing.title : reopened.meetings[0].duration == 0.1 else {
                throw Problem("A failed final save left a stale editable row masking the recording.")
            }
        }
        print("PUBLICATION FAILURE PASSED · retry after storage failure and existing document protected")
    }
}
