import Foundation

struct Library: Sendable {
    let root: URL
    init(root: URL = URL.applicationSupportDirectory.appending(path: "Open Scribe Studio/Meetings")) {
        self.root = root
    }
    func folder(_ m: Meeting) -> URL { root.appending(path: m.id.uuidString, directoryHint: .isDirectory) }
    func file(_ m: Meeting, _ name: String) -> URL { folder(m).appending(path: name) }
    func listeningMix(_ m: Meeting) -> URL { file(m, "listening-v1.caf") }

    func hasListeningMix(_ m: Meeting) -> Bool {
        let attributes = try? listeningMix(m).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return attributes?.isRegularFile == true && (attributes?.fileSize ?? 0) > 0
    }

    func hasMacTrack(_ m: Meeting) -> Bool {
        m.hasMacAudio != false && FileManager.default.fileExists(atPath: file(m, "mac.caf").path)
    }

    func needsListeningMix(_ m: Meeting) -> Bool {
        let fm = FileManager.default
        return m.source == "microphone.caf" && !hasListeningMix(m)
            && (m.automaticMix == true || hasMacTrack(m))
            && fm.fileExists(atPath: file(m, m.source).path)
    }

    func audio(_ m: Meeting) -> URL {
        let fm = FileManager.default
        if hasListeningMix(m) { return listeningMix(m) }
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
    func save(_ m: Meeting) throws {
        try FileManager.default.createDirectory(at: folder(m), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(m).write(to: file(m,"meeting.json"), options: .atomic)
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
                let m = try JSONDecoder().decode(Meeting.self, from: Data(contentsOf: dir.appending(path: "meeting.json")))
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
