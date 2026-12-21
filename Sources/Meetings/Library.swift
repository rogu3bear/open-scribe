import AVFAudio
import Foundation

struct Library: Sendable {
    let root: URL
    init(root: URL = URL.applicationSupportDirectory.appending(path: "Open Scribe Studio/Meetings")) {
        self.root = root
    }
    func folder(_ m: Meeting) -> URL { root.appending(path: m.id.uuidString, directoryHint: .isDirectory) }
    func file(_ m: Meeting, _ name: String) -> URL { folder(m).appending(path: name) }
    private func listeningCopies(_ m: Meeting) -> [URL] {
        let automatic = m.automaticMix == true && m.source == "microphone.caf"
        return (automatic ? [3, 2, 1] : [1]).map { file(m, "listening-v\($0).caf") }
    }

    func listeningMix(_ m: Meeting) -> URL { listeningCopies(m)[0] }

    private func playableFile(_ url: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let audio = try? AVAudioFile(forReading: url) else { return false }
        return audio.length > 0
    }

    func hasListeningMix(_ m: Meeting) -> Bool { playableFile(listeningMix(m)) }

    func hasMacTrack(_ m: Meeting) -> Bool {
        m.hasMacAudio != false && FileManager.default.fileExists(atPath: file(m, "mac.caf").path)
    }

    func needsListeningMix(_ m: Meeting) -> Bool {
        guard !hasListeningMix(m) else { return false }
        // Don't downgrade an existing two-sided mix if a source went missing.
        if m.hasMacAudio != false, !hasMacTrack(m),
           listeningCopies(m).dropFirst().contains(where: playableFile) { return false }
        if m.recovered == true { return true }
        return m.source == "microphone.caf" && (m.automaticMix == true || hasMacTrack(m))
            && FileManager.default.fileExists(atPath: file(m, m.source).path)
    }

    func audio(_ m: Meeting) -> URL {
        let fm = FileManager.default
        if let copy = listeningCopies(m).first(where: playableFile) { return copy }
        let original = file(m, m.source)
        if m.source == "mac.caf" || (!hasMacTrack(m) && fm.fileExists(atPath: original.path)) {
            return original
        }
        return speech(m)
    }

    func speech(_ m: Meeting) -> URL {
        let mix = file(m, "playback.caf")
        return FileManager.default.fileExists(atPath: mix.path) ? mix : file(m, m.source)
    }
    func save(_ m: Meeting, new: Bool = false) throws {
        let data = try JSONEncoder().encode(m)
        let destination = file(m, "meeting.json")
        if new {
            // Publish a complete document only if another writer hasn't
            // already saved one. A hard link cannot replace an existing file.
            let temp = file(m, ".save-\(UUID().uuidString)")
            try data.write(to: temp, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: temp) }
            try FileManager.default.linkItem(at: temp, to: destination)
        } else {
            try FileManager.default.createDirectory(at: folder(m), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: destination, options: .atomic)
        }
    }
    // A retry may change both turn boundaries and speaker numbers. Keep the
    // exact previous document instead of guessing how old edits map to new turns.
    func archiveTranscript(_ meeting: Meeting) throws {
        guard !meeting.turns.isEmpty else { return }
        let previous = file(meeting, "previous-\(UUID().uuidString).json")
        try FileManager.default.copyItem(at: file(meeting, "meeting.json"), to: previous)
    }
    func load() throws -> (meetings: [Meeting], unreadable: Int) {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var unreadable = 0
        var list: [Meeting] = []
        for dir in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            guard let id = UUID(uuidString: dir.lastPathComponent) else { continue }
            do {
                guard try dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                    throw Problem("Redirected folder")
                }
                let document = dir.appending(path: "meeting.json")
                if !fm.fileExists(atPath: document.path) {
                    guard let lock = try RecordingLock(dir) else { continue }
                    defer { withExtendedLifetime(lock) {} }
                    if !fm.fileExists(atPath: document.path) {
                        let restored = try recover(dir, id: id)
                        try save(restored, new: true)
                        list.append(restored)
                        continue
                    }
                }
                let attrs = try document.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard attrs.isRegularFile == true, attrs.isSymbolicLink == false else { throw Problem("Invalid meeting file.") }
                let m = try JSONDecoder().decode(Meeting.self, from: Data(contentsOf: document))
                guard m.id == id, m.source == "microphone.caf" || m.source == "mac.caf" ||
                        (m.source.hasPrefix("original.") && !m.source.contains("/")) else {
                    throw Problem("Invalid source")
                }
                list.append(m)
            } catch { unreadable += 1 }
        }
        return (list.sorted { $0.date > $1.date }, unreadable)
    }
}
