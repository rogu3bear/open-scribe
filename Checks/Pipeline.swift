import AVFoundation
import AppKit
import Speech
import Foundation

@main struct PipelineCheck {
    static func main() async {
        do { try await check() }
        catch { print("Failed:", error.localizedDescription); exit(1) }
    }
    @MainActor static func check() async throws {
        let monitor = FocusMonitor()
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { monitor.activated = true }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let root = URL(filePath: CommandLine.arguments[1])
        let library = Library(root: root)
        try checkNamesAndVoices()
        checkLiveStats()
        checkInterruptions()
        checkSharedChannel()
        try await checkStereo(library)
        checkRecurringVoices()
        try checkCapture(root)
        if ProcessInfo.processInfo.environment["SECOND_VOICE"] == nil {
            try await TitleChecks.run(root)
            try await checkLive(root)
        }
        var m = Meeting(title: "Planning session", source: "original.m4a", language: "en-US")
        try library.save(m)
        try FileManager.default.copyItem(at: root.appending(path: "meeting.m4a"), to: library.file(m, m.source))
        let (prepared, signal) = try await Audio.render(m, library: library)
        m = prepared
        let audio = library.speech(m)
        print("Decoded", m.duration, m.levels.count)
        print("Languages:", await SpeechTranscriber.installedLocales, Intelligence.availability ?? "AI ready")
        let parts = try await Intelligence.phrases(audio: audio, language: m.language) { text, _ in print(text) }
        // Simulate timing that assigns the existing inter-utterance silence
        // to the next word. The control has no source switch or punctuation.
        if ProcessInfo.processInfo.environment["SECOND_VOICE"] == nil {
            guard parts.count >= 2 else { throw Problem("Missing synthetic reply.") }
            let first = Phrase(start: parts[0].start, end: parts[0].end, text: "before the reply")
            let finish = parts[1].start + 0.4
            let onset = signal.wordOnset(start: first.end, end: finish)
            precondition(!first.shouldSplit(before: first.end, through: finish, switched: false))
            precondition(first.shouldSplit(before: onset, through: finish, switched: false))
            precondition(abs(onset - parts[1].start) < 0.2)
            print("HIDDEN PAUSE PASSED · mono speech with delayed reply")
        }
        let voices = try Voices(models: URL(filePath: CommandLine.arguments[2]))
        let file = try AVAudioFile(forReading: audio)
        let embeddings = try parts.map { try voices.embedding($0, file: file) }
        for (i, part) in parts.enumerated() {
            print(part.start, part.end, part.text, embeddings.map { String(format: "%.2f", Voices.cosine(embeddings[i], $0)) })
        }
        var sameChannel = LiveSpeakers()
        for (part, vector) in zip(parts, embeddings) {
            sameChannel.add(part, side: 1, vector: vector, english: true)
        }
        let single = ProcessInfo.processInfo.environment["SECOND_VOICE"] == "Samantha"
        guard sameChannel.snapshot.turns.map(\.voice) == (single ? [0,0,0,0] : [0,1,0,1]),
              sameChannel.snapshot.people.allSatisfy({ $0.confidence != nil }) else {
            throw Problem("Live voice matching lost a recurring speaker on one channel.")
        }
        print("LIVE VOICES PASSED · same-channel assignments", sameChannel.snapshot.turns.map(\.voice))
        m.turns = try voices.label(parts, audio: audio, count: 0) { _, _ in }
        print(m.transcript)
        print("Notes availability", Intelligence.availability ?? "available")
        if Intelligence.availability == nil {
            do {
                m.notes = try await Intelligence.notes(m) { text, _ in print(text) }
                print(m.notes)
            } catch { print("Notes failed:", error.localizedDescription) }
        }
        let longSample = Array(repeating: parts, count: 8).flatMap { $0 }
        let repeated = try voices.identify(longSample, audio: audio, count: 0) { _, _ in }
        if ProcessInfo.processInfo.environment["SECOND_VOICE"] == "Samantha" {
            guard m.voices.count == 1 else { throw Problem("A single voice was split.") }
            precondition(Set(repeated).count == 1)
            print("SINGLE VOICE PASSED")
            // The same synthetic timbre on opposite channels isolates
            // source separation from the existing pitch and embedding test.
            var map = SourceMap(votes: Array(repeating: 0, count: Int(ceil(m.duration * 20))))
            for (index, part) in parts.enumerated() {
                for frame in Int(part.start * 20)..<Int(part.end * 20) { map.votes[frame] = index % 2 == 0 ? 1 : -1 }
            }
            let split = try voices.label(parts, audio: audio, count: 0, sources: map) { _, _ in }
            guard split.map(\.voice) == [0, 1, 0, 1] else { throw Problem("Source separation failed.") }
            print("MATCHING TIMBRE ON ALTERNATING TRACKS PASSED")
            return
        }
        guard m.turns.count >= 4, m.voices.count == 2, m.turns[0].voice == m.turns[2].voice,
              m.turns[1].voice == m.turns[3].voice else { throw Problem("Unexpected speaker order.") }
        precondition(Set(repeated).count == 2)
        m.names[0] = "Taylor"
        m.correct(m.turns[0].id, text: "Revised.", voice: 1)
        try library.save(m)
        let saved = try library.load().meetings[0]
        precondition(saved.turns == m.turns && saved.notes.isEmpty && saved.markdown.contains("Taylor") &&
                     saved.subtitles.contains("-->") && saved.turns[0].original != nil)
        let player = try AVAudioPlayer(contentsOf: library.audio(m))
        precondition(abs(player.duration - m.duration) < 0.1)
        print("PIPELINE PASSED")
        if ProcessInfo.processInfo.environment["SECOND_VOICE"] == nil {
            let local = Library(root: root.appending(path: "Workspace"))
            let studio = Studio(library: local, models: URL(filePath: CommandLine.arguments[2]))
            let source = root.appending(path: "New Recording 27.m4a")
            try FileManager.default.copyItem(at: root.appending(path: "meeting.m4a"), to: source)
            let input = try Data(contentsOf: source)
            studio.bringIn(source)
            try await TitleChecks.wait(studio)
            guard let item = studio.selected, item.turns.count >= 4, item.voices.count == 2,
                  studio.issue == nil else { throw Problem(studio.issue ?? "Import failed.") }
            print("Generic import title", item.title)
            guard item.title.localizedCaseInsensitiveContains("budget") else {
                throw Problem("The planning meeting still has no budget title.")
            }
            studio.seek(item.turns[1].start)
            precondition(abs(studio.playhead - item.turns[1].start) < 0.05)
            studio.stopPlayback()
            try await TitleChecks.retryRecording(root, audio: local.speech(item), models: studio.models)
            try await TitleChecks.interrupted(root, samples: speechSamples(root), models: studio.models)
            studio.update { $0.title = "Meeting · my own name" }
            studio.update { $0.names[0] = "Morgan"; $0.personalNotes = "Review the budget." }
            studio.update { $0.correct(item.turns[0].id, text: "Updated.", voice: 1) }
            let reopened = Studio(library: local, models: studio.models)
            guard let saved = reopened.selected, saved.title == "Meeting · my own name", saved.turns[0].voice == 1,
                  saved.transcript.contains("Morgan"), saved.subtitles.contains("Updated."), saved.markdown.contains("Review the budget."),
                  try Data(contentsOf: source) == input else { throw Problem("Reopen failed.") }
            reopened.process()
            reopened.cancel()
            try await TitleChecks.wait(reopened)
            precondition(reopened.selected?.turns == saved.turns)
            precondition(reopened.notice?.hasPrefix("Transcription cancelled.") == true && reopened.issue == nil)
            let folder = local.folder(saved)
            func backups() throws -> [URL] {
                try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix("previous-") }
            }
            let cancelled = try backups()
            precondition(cancelled.isEmpty)
            let prior = try Data(contentsOf: local.file(saved, "meeting.json"))
            reopened.process()
            try await TitleChecks.wait(reopened)
            let copies = try backups()
            guard copies.count == 1, try Data(contentsOf: copies[0]) == prior,
                  reopened.issue == nil, reopened.notice == nil, reopened.selected?.personalNotes == saved.personalNotes,
                  reopened.selected?.title == saved.title,
                  try Data(contentsOf: source) == input else { throw Problem("Retry preservation failed.") }
            print("RETRY PASSED · prior corrected transcript archived, personal notes and original retained")
            print("WORKSPACE PASSED · import, seek, corrections, reopen, cancel, original retained")
            try await checkMix(library)
        }
        guard !monitor.activated && !NSApp.isActive else { throw Problem("Check process became active.") }
        print("TEST PROCESS STAYED INACTIVE")
    }

    @MainActor final class FocusMonitor { var activated = false }

    static func checkInterruptions() {
        let clause = Phrase(start: 0, end: 1.2, text: "I was going to")
        precondition(clause.shouldSplit(before: 1.46, through: 1.8, switched: false))
        precondition(clause.shouldSplit(before: 1.2, through: 1.6, switched: true))
        precondition(!clause.shouldSplit(before: 1.28, through: 1.7, switched: false))
        let cutoff = Phrase(start: 0, end: 0.8, text: "Before you—")
        precondition(cutoff.shouldSplit(before: 0.8, through: 1.2, switched: false))
        let question = Phrase(start: 0, end: 0.42, text: "Right?")
        precondition(question.shouldSplit(before: 0.48, through: 0.8, switched: false))

        let votes = SourceMap(votes: [1,1,1,1,0,0,0,0,1,1,1,1])
        precondition(votes.dominant(start: 0.2, end: 0.4) == 1)
        let handoff = SourceMap(votes: [1,1,1,1,0,0,0,0,-1,-1,-1,-1])
        precondition(handoff.dominant(start: 0.2, end: 0.4) == 0)
        precondition(handoff.dominant(start: 0, end: 0.6) == 0)
        precondition(SourceMap(votes: [0,1,0]).dominant(start: 0, end: 0.15) == 0)
        let overlap = SourceMap(votes: [1,1,1,0,0,0,0,-1])
        precondition(overlap.dominant(start: 0, end: 0.4) == 0)
        let delayed = SourceMap(votes: [0,0,0,0,0,-1,-1,-1])
        precondition(delayed.dominant(start: 0, end: 0.4) == -1)
        precondition(delayed.dominant(start: 0, end: 0.2) == 0)
        precondition(delayed.replySource(start: 0, end: 0.2) == -1)
        precondition(handoff.replySource(start: 0, end: 0.2) == 0)

        let labels = [0,1,0,1,0,1,0,1]
        let duration = [2.0,2,2,2,2,2,0.4,0.6]
        let corrected = Voices.resolveReplies(labels, sources: [1,-1,1,-1,1,-1,-1,1], durations: duration)
        precondition(corrected == [0,1,0,1,0,1,1,0])
        for shared in [0,1] {
            let ambiguous = Array(repeating: shared, count: labels.count)
            precondition(Voices.resolveReplies(labels, sources: ambiguous, durations: duration) == labels)
        }
        print("INTERRUPTIONS PASSED · brief reply, overlap, pause, shared channel and isolated click")
    }

    static func checkSharedChannel() {
        let quiet = Array(repeating: Float(0), count: 6)
        let voiced = Array(repeating: Float(0.4), count: 8)
        let delayed = SourceMap(peaks: quiet + voiced)
        precondition(delayed.wordOnset(start: 0, end: 0.7) == 0.3)
        precondition(SourceMap(peaks: voiced + quiet + voiced).wordOnset(start: 0, end: 1.1) == 0)
        precondition(SourceMap(peaks: quiet + quiet).wordOnset(start: 0, end: 0.6) == 0)
        precondition(delayed.wordOnset(start: 0, end: 0.2) == 0)

        // Same channel, same flanking speaker. A tie alone is insufficient:
        // require a local acoustic match and preserve clear interruptions.
        func middle(score: Float, match: Float, source: Int = 1, gap: Double = 0.1) -> Int {
            let samples: [[Float]] = [[1,0], [match,sqrt(1-match*match)], [1,0]]
            return Voices.assign([[0.8,0.1],[0.4,score],[0.9,0.2]], samples: samples,
                                 sources: [1,source,1], durations: [2,0.6,2], gaps: [0,gap,0.1])[1]
        }
        precondition(middle(score: 0.45, match: 0.7) == 0)
        precondition(middle(score: 0.45, match: 0.2) == 1)
        precondition(middle(score: 0.65, match: 0.7) == 1)
        precondition(middle(score: 0.45, match: 0.7, source: -1) == 1)
        precondition(middle(score: 0.45, match: 0.7, gap: 1) == 1)
        print("SHARED CHANNEL PASSED · delayed onset, weak match, clear interruption and source change")
    }

    static func checkStereo(_ library: Library) async throws {
        for separated in [false,true] {
            let meeting = Meeting(title: "Synthetic stereo", source: "original.caf", language: "en-US")
            try library.save(meeting)
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 192000)!
            pcm.frameLength = pcm.frameCapacity
            for i in 0..<Int(pcm.frameLength) {
                let value = Float(0.25) * sin(Float(i) / 10)
                pcm.floatChannelData![0][i] = separated && i >= 96000 ? 0 : value
                pcm.floatChannelData![1][i] = separated && i < 96000 ? 0 : value
            }
            let url = library.file(meeting, meeting.source)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: pcm)
            let (mix, map) = try await Audio.render(meeting, library: library)
            precondition(abs(mix.duration - 4) < 0.01)
            precondition(map.dominant(start: 0.5, end: 1.5) == (separated ? 1 : 0))
            precondition(map.dominant(start: 2.5, end: 3.5) == (separated ? -1 : 0))
            precondition(mix.levels.allSatisfy { $0 > 0.1 })
        }
        print("STEREO PASSED · independent channels and mirrored channels")
    }

    static func checkRecurringVoices() {
        // The former farthest-first count fills all eight slots when
        // pitch changes create distinct variants of two recurring voices.
        let basis: [[Float]] = (0..<8).map { i in (0..<8).map { $0 == i ? 1 : 0 } }
        let variants = (0..<80).map { $0 % 8 }
        let durations = variants.map { _ in 3.0 }
        let neutral = variants.map { _ in 0 }
        let vectors = variants.map { basis[$0] }
        let provisional = Voices.cluster(vectors, count: 0, durations: durations)
        precondition(Set(provisional).count == 8)
        let recurring = variants.map { $0 % 2 }
        let voices = Voices.consolidate(provisional, timbre: recurring.map { basis[$0] },
                                         sources: neutral, durations: durations)
        precondition(voices == recurring)
        precondition(Voices.consolidate(provisional, timbre: vectors, sources: neutral, durations: durations) == variants)
        let same = variants.map { _ in basis[0] }
        let sources = recurring.map { $0 == 0 ? 1 : -1 }
        precondition(Voices.consolidate(provisional, timbre: same, sources: sources, durations: durations) == recurring)
        precondition(Set(Voices.consolidate(provisional, timbre: same, sources: neutral, durations: durations)).count == 1)
        let overlap = Array(repeating: 2, count: 10)
        let combined = Voices.consolidate(recurring + overlap, timbre: (recurring + overlap).map { basis[$0] },
                                           sources: sources + Array(repeating: 0, count: overlap.count),
                                           durations: durations + Array(repeating: 2, count: overlap.count))
        precondition(Set(combined).count == 2 && Array(combined.prefix(recurring.count)) == recurring)
        var isolated = recurring
        isolated[0] = 2
        let reassigned = Voices.consolidate(isolated, timbre: isolated.map { basis[$0] },
                                            sources: neutral, durations: durations)
        precondition(Set(reassigned).count == 2 && reassigned.count == isolated.count)
        print("RECURRING VOICES PASSED · pitch splits, isolated phrase, distinct tracks and eight separate voices")
    }

    static func checkNamesAndVoices() throws {
        var m = Meeting(title: "Synthetic", source: "microphone.caf", language: "en-US")
        m.turns = [
            Turn(start: 0, end: 2, voice: 0, text: "Hi, I’m Ada. Can you hear me?"),
            Turn(start: 2, end: 4, voice: 1, text: "My name is Jo García from sales."),
            Turn(start: 4, end: 5, voice: 2, text: "Thanks, Ada. I'm ready.")
        ]
        precondition(m.suggestedNames == [0:"Ada", 1:"Jo García"] && m.names.isEmpty && m.transcript.contains("Speaker 1:"))
        m.turns[2].text = "I'm Ada."
        precondition(m.suggestedNames[0] == nil && m.suggestedNames[2] == nil)
        m.names[1] = "Joseph"
        precondition(m.suggestedNames.isEmpty)
        let phrase = Phrase(start: 0, end: 4.45, text: "We need another")
        precondition(!phrase.shouldSplit(before: 4.46, through: 4.8, switched: false))
        precondition(phrase.shouldSplit(before: 4.46, through: 4.8, switched: true))
        precondition(phrase.shouldSplit(before: 5.1, through: 5.4, switched: false))
        var clause = Phrase(start: 3.84, end: 8.46, text: "We can discuss it now,")
        precondition(!clause.shouldSplit(before: 8.46, through: 9.36, switched: false))
        precondition(clause.shouldSplit(before: 8.46, through: 9.36, switched: true))
        clause.text = "Can we discuss it now?"
        precondition(clause.shouldSplit(before: 8.46, through: 9.36, switched: false))
        let vectors: [[Float]] = [[0,0,1], [1,0,0], [0,1,0], [1,0,0], [0,1,0]]
        let labels = Voices.cluster(vectors, count: 0, durations: [0.2, 2, 3, 2, 3])
        precondition(Set(labels).count == 2 && labels[1] == labels[3] && labels[2] == labels[4])
        precondition(MeetingMix.vote(0.4, 0.001) == 1)
        precondition(MeetingMix.vote(0.001, 0.4) == -1)
        precondition(MeetingMix.vote(0.4, 0.4) == 0)
        print("NAMES, SHORT REPLY AND AUTOMATIC SOURCE CHECKS PASSED")
    }

    static func checkCapture(_ root: URL) throws {
        let queue = DispatchQueue(label: "synthetic.capture")
        let mixer = LiveMixer()
        for mac in [false, true] {
            let track = Track(folder: root, mac: mac, queue: queue, mixer: mixer)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                       channels: mac ? 2 : 1, interleaved: !mac)!
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
            pcm.frameLength = 4800
            for channel in 0..<Int(format.channelCount) {
                for i in 0..<4800 { pcm.floatChannelData![channel][i] = 0.1 * sin(Float(i) / 8) }
            }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
                                            presentationTimeStamp: CMTime(seconds: 1, preferredTimescale: 48000),
                                            decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
                sampleCount: 4800, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
            guard status == noErr, let sample,
                CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
                    blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList) == noErr
            else { throw Problem("Synthetic capture sample failed.") }
            try queue.sync {
                track.begin(1)
                track.write(sample)
                guard track.power > 0 && track.end() else { throw Problem("Track did not capture audio.") }
            }
            let saved = try AVAudioFile(forReading: track.url)
            guard saved.length == 4800, saved.processingFormat.channelCount == format.channelCount
            else { throw Problem("Incorrect original audio format.") }
        }
        print("CAPTURE PASSED · mono microphone and stereo Mac sample buffers")
    }

    // A soft synthetic voice speaks through a delayed copy of the other
    // voice. Measure the contribution of that reply against a leak-only run.
    static func checkSimultaneousSpeech(_ samples: [Float]) throws {
        let length = 2 * 48000
        let remoteStart = Int(4.2 * 48000)
        let local = Array(samples.prefix(length))
        let remote = Array(samples[remoteStart..<(remoteStart+length)])
        let micScale = 0.006 / Audio.power(local[...])
        let macScale = 0.065 / Audio.power(remote[...])
        let delay = 3745
        var reference = MeetingMix(automatic: true), talk = MeetingMix(automatic: true)
        var contribution: Float = 0, power: Float = 0
        var count = 0, lost = 0
        for i in stride(from: 0, to: length, by: MeetingMix.frames) {
            let span = i..<(i+MeetingMix.frames)
            let far = span.map { remote[$0] * macScale }
            let leak = span.map { $0 >= delay ? remote[$0-delay] * macScale * 0.35 : 0 }
            let voice = span.map { local[$0] * micScale }
            let alone = reference.process(mic: leak, left: far, right: far)
            let together = talk.process(mic: zip(voice,leak).map(+), left: far, right: far)
            guard Audio.power(voice[...]) > 0.0015, Audio.power(leak[...]) > 0.002 else { continue }
            var dot: Float = 0, energy: Float = 0
            for k in voice.indices {
                dot += voice[k] * (together.left[k] - alone.left[k])
                energy += voice[k] * voice[k]
            }
            contribution += dot
            power += energy
            count += 1
            if dot < energy * 0.5 { lost += 1 }
        }
        print("Simultaneous synthetic voices · windows", count, "lost", lost, "mic gain", contribution / power)
        guard count >= 5, lost == 0, contribution > power else { throw Problem("Quiet voice lost during overlap.") }
    }

    static func speechSamples(_ root: URL) throws -> [Float] {
        let data = try Data(contentsOf: root.appending(path: "meeting.pcm"))
        return data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4).map {
                Float(bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self)) / 32768
            }
        }
    }

    static func checkLiveStats() {
        var call = LiveSpeakers()
        call.add(Phrase(start: 0, end: 3, text: "First sentence."), side: -1, vector: [1,0], english: true)
        call.add(Phrase(start: 3.2, end: 6, text: "Pitch changed."), side: -1, vector: [0.6,0.8], english: true)
        call.add(Phrase(start: 6, end: 8, text: "Reply."), side: 1, vector: [1,0], english: true)
        call.add(Phrase(start: 8.2, end: 10, text: "Still here."), side: 0, vector: [0.6,0.8], english: true)
        call.add(Phrase(start: 12, end: 13, text: "Yes."), side: -1, vector: [0.45,0.893], english: true)
        precondition(call.snapshot.turns.map(\.voice) == [0,0,1,1,0])
        var preview = call
        let guest = Phrase(start: 13.2, end: 16, text: "I'm Sam.")
        preview.add(guest, side: -1, vector: [0,1], english: true, provisional: true)
        precondition(preview.snapshot.people.count == 2 && preview.snapshot.people[0].name == nil)
        call.add(guest, side: -1, vector: [0,1], english: true)
        precondition(call.snapshot.people.count == 3 && call.snapshot.people[2].name == "Sam")
        precondition(call.snapshot.people[0].name == nil)
        call.add(Phrase(start: 19, end: 22, text: "Back again."), side: -1, vector: [1,0], english: true)
        precondition(call.snapshot.turns.last?.voice == 0)
        print("LIVE CONTINUITY PASSED · pitch drift, ambiguous source, short reply and new guest")

        var live = LiveSpeakers()
        live.add(Phrase(start: 0, end: 2, text: "My name is Ada."), side: 1, vector: [1,0], english: true)
        var draft = live
        draft.add(Phrase(start: 3, end: 4, text: "Wrong words."), side: 1, vector: [1,0], english: true)
        precondition(draft.snapshot.people[0].words == 6 && live.snapshot.people[0].words == 4)
        live.add(Phrase(start: 3, end: 5, text: "Thanks, Ada."), side: 1, vector: [0,1], english: true)
        live.add(Phrase(start: 6, end: 7, text: "Welcome!"), side: 1, vector: [0.8,0.6], english: true)
        let people = live.snapshot.people
        precondition(people.count == 2 && people[0].name == "Ada" && people[1].name == nil)
        precondition(people[0].seconds == 3 && people[0].words == 5 && people[0].confidence == 80)
        precondition(people[1].seconds == 2 && people[1].words == 2 && people[1].confidence == nil)
        live.add(Phrase(start: 8, end: 10, text: "I'm Ada."), side: -1, vector: [1,0], english: true)
        precondition(live.snapshot.people.count == 3 && live.snapshot.people.allSatisfy { $0.name == nil })
        for i in 10..<115 {
            live.add(Phrase(start: Double(i), end: Double(i+1), text: "Again."), side: -1, vector: nil, english: true)
        }
        precondition(live.snapshot.turns.count == 100 && live.snapshot.people[2].seconds == 107)
        let savedDraft = live.snapshot
        for i in 115..<315 {
            live.add(Phrase(start: Double(i), end: Double(i+1), text: "Line \(i)"), side: -1, vector: nil, english: true)
        }
        let lines = live.snapshot.transcript.components(separatedBy: "\n\n")
        precondition(lines.count == 309 && lines.first == "[00:00] Speaker 1: My name is Ada.")
        precondition(lines.last == "[05:14] Speaker 3: Line 314" && !lines.contains { $0.contains("Wrong words") })
        precondition(savedDraft.transcript.components(separatedBy: "\n\n").count == 109)
        print("LIVE STATS PASSED · revisions, names, shared channel, recurring voices, confidence and totals")
    }

    static func checkLive(_ root: URL) async throws {
        let samples = try speechSamples(root)
        try checkSimultaneousSpeech(samples)
        let mixer = LiveMixer()
        let events = AsyncStream.makeStream(of: LiveTranscript.self)
        let task = Task { [stream = mixer.blocks.stream] in
            try await LiveSpeech.listen(stream, language: "en-US", models: URL(filePath: CommandLine.arguments[2])) {
                events.continuation.yield($0)
            }
        }
        for start in stride(from: 0, to: samples.count, by: 4800) {
            let chunk = Array(samples[start..<min(samples.count, start + 4800)])
            mixer.add(chunk, at: start, mac: start >= 4 * 48000)
            try await Task.sleep(for: .milliseconds(60))
        }
        events.continuation.finish()
        var drafts = [String]()
        var split = false
        for await draft in events.stream {
            drafts.append(draft.turns.map(\.text).joined(separator: " ").lowercased())
            if let first = draft.turns.first(where: { $0.text.lowercased().contains("budget") }),
               let second = draft.turns.first(where: { $0.text.lowercased().contains("friday") }),
               first.voice != second.voice, draft.people.count >= 2,
               draft.people.allSatisfy({ $0.words > 0 && $0.seconds > 0 }) { split = true }
        }
        mixer.finish()
        try await task.value
        guard drafts.contains(where: { $0.contains("budget") }),
              drafts.contains(where: { $0.contains("friday") }) else {
            throw Problem("Missing live speech before stop: " + (drafts.last ?? "none"))
        }
        guard split else { throw Problem("Live speakers did not separate before Stop.") }
        print("LIVE PREVIEW PASSED ·", drafts.count, "updates before stop, mic and Mac text")
    }

    static func checkMix(_ library: Library) async throws {
        let meeting = Meeting(title: "Stereo mix", source: "microphone.caf", language: "en-US")
        try library.save(meeting)
        for (name, channels) in [("microphone.caf", 1), ("mac.caf", 2)] {
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: AVAudioChannelCount(channels))!
            let output = try AVAudioFile(forWriting: library.file(meeting, name), settings: format.settings)
            let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)!
            samples.frameLength = samples.frameCapacity
            for channel in 0..<channels {
                for frame in 0..<48000 {
                    let active = (frame < 24000) == (channels == 1)
                    samples.floatChannelData![channel][frame] = active ? 0.25 * sin(Float(frame) / 10) : 0
                }
            }
            try output.write(from: samples)
        }
        let (mix, map) = try await Audio.render(meeting, library: library)
        precondition(map.dominant(start: 0, end: 0.45) == 1)
        precondition(map.dominant(start: 0.55, end: 1) == -1)
        precondition(map.dominant(start: 0, end: 1) == 0)
        guard abs(mix.duration - 1) < 0.01, mix.levels.first ?? 0 > 0.1, mix.levels.last ?? 0 > 0.1 else {
            throw Problem("One source is missing from the mix.")
        }
        print("BOTH SYNTHETIC SOURCES PRESENT")
    }
}
