import Foundation

// A kernel lock follows the directory, not the replaceable checkpoint.
// It is released even if the recording process exits without running Stop.
final class RecordingLock {
    private let fd: Int32

    init?(_ folder: URL) throws {
        let handle = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard handle >= 0 else { throw Problem("Cannot open recording folder.") }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(handle)
            if busy { return nil }
            throw Problem("Cannot lock recording folder.")
        }
        fd = handle
    }

    deinit { close(fd) }
}

struct RecordingProgress: Codable, Sendable {
    var meeting: Meeting
    let requestedMac: Bool
    var microphoneFrames: Int64 = 0
    var macFrames: Int64 = 0
}

// Create a separate draft before starting the devices. Never rewrite the
// completed document during recording. Only one checkpoint can be in flight.
@MainActor final class RecordingJournal {
    private let lock: RecordingLock
    private let draft: URL
    private let initial: RecordingProgress
    private var next = 5.0
    private var pending: Task<Void, Never>?

    init(_ meeting: Meeting, in library: Library, requestedMac: Bool) throws {
        let folder = library.folder(meeting)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        guard let lock = try RecordingLock(folder) else { throw Problem("This recording is already open.") }
        self.lock = lock
        draft = folder.appending(path: "recording.json")
        initial = RecordingProgress(meeting: meeting, requestedMac: requestedMac)
        try JSONEncoder().encode(initial).write(to: draft, options: .atomic)
    }

    func checkpoint(_ capture: Capture, at time: Double) {
        guard time >= next, pending == nil else { return }
        next = time + 5
        let progress = capture.progress(initial)
        pending = Task {
            // A failed update leaves the last atomic checkpoint intact.
            // Never interrupt the original file writers to retry a sidecar.
            try? await Self.write(progress, to: draft)
            pending = nil
        }
    }

    @concurrent private static func write(_ progress: RecordingProgress, to url: URL) async throws {
        try JSONEncoder().encode(progress).write(to: url, options: .atomic)
    }

    func drain() async { await pending?.value }

    func committed() { try? FileManager.default.removeItem(at: draft) }
}
