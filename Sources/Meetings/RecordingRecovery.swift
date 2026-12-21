import AVFoundation

extension Library {
    // The caller holds the directory lock and has established that there
    // is no completed meeting. Never open a device or change a source file.
    func recover(_ dir: URL, id: UUID) throws -> Meeting {
        let fm = FileManager.default
        let draft = dir.appending(path: "recording.json")
        let progress: RecordingProgress
        if fm.fileExists(atPath: draft.path) {
            let attrs = try draft.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink == false else { throw Problem("Invalid recording checkpoint.") }
            progress = try JSONDecoder().decode(RecordingProgress.self, from: Data(contentsOf: draft))
            guard progress.meeting.id == id, progress.meeting.source == "microphone.caf" else {
                throw Problem("Recording checkpoint does not match its folder.")
            }
        } else {
            // Only adopt an unmistakable orphan consisting solely of original
            // tracks. Ambiguous folders or a broken document need inspection.
            let names = try fm.contentsOfDirectory(atPath: dir.path)
            guard !names.isEmpty, Set(names).isSubset(of: ["microphone.caf", "mac.caf"]) else {
                throw Problem("Unrecognized recording folder.")
            }
            let date = try dir.resourceValues(forKeys: [.creationDateKey]).creationDate ?? Date()
            let title = "Recovered · " + date.formatted(date: .abbreviated, time: .shortened)
            let m = Meeting(id: id, title: title, date: date, source: "microphone.caf",
                            language: Locale.current.identifier(.bcp47), automaticMix: true)
            progress = RecordingProgress(meeting: m, requestedMac: names.contains("mac.caf"))
        }
        let mic = (try? RecoveredAudio(dir.appending(path: "microphone.caf"), mac: false).length) ?? 0
        let mac = (try? RecoveredAudio(dir.appending(path: "mac.caf"), mac: true).length) ?? 0
        let frames = max(mic, mac)
        guard frames > 0 else { throw Problem("No playable samples in interrupted recording.") }
        var m = progress.meeting
        m.recovered = true
        m.duration = Double(frames) / 48000
        m.hasMacAudio = mac > 0
        if mic == 0 { m.source = "mac.caf" }
        var gaps = (m.gaps ?? []).filter {
            let trackEnd = Double($0.mac ? mac : mic)/48000
            return $0.start < trackEnd && ($0.end ?? trackEnd) <= trackEnd
        }
        if frames - mic >= 12000 || mic == 0 {
            gaps.append(AudioGap(mac: false, start: Double(mic)/48000, end: nil, storage: false))
        }
        if progress.requestedMac && (frames - mac >= 12000 || mac == 0) {
            gaps.append(AudioGap(mac: true, start: Double(mac)/48000, end: nil, storage: false))
        }
        m.gaps = gaps.isEmpty ? nil : gaps.sorted { $0.start < $1.start }
        var warning = "Recovered after an interruption."
        if mic == 0 { warning += " Only Mac audio was readable." }
        else if progress.requestedMac && mac == 0 { warning += " Only microphone audio was readable." }
        if mic < progress.microphoneFrames || mac < progress.macFrames { warning += " Part of the recording is missing." }
        m.warning = [warning, m.warning].filter { !$0.isEmpty }.joined(separator: " ")
        return m
    }
}
