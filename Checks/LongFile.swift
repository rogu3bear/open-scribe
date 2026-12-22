import AppKit
import CryptoKit

// Import, transcribe, reopen, export and cancel a long synthetic recording
// through the same session controller as the app. Every minute opens with a
// spoken checkpoint number, so the words themselves verify the timestamps.
@main struct LongFileCheck {
    static func main() async {
        do { try await check() }
        catch { print("Failed:", error.localizedDescription); exit(1) }
    }

    struct Update { var at: Duration; var work: String; var progress: Double? }

    @MainActor static func check() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let recording = URL(filePath: CommandLine.arguments[1])
        let root = URL(filePath: CommandLine.arguments[2])
        let models = URL(filePath: CommandLine.arguments[3])
        let minutes = Int(CommandLine.arguments[4])!
        let length = clockText(Double(minutes) * 60)
        let source = try digest(recording)
        let clock = ContinuousClock()
        print("Memory before", megabytes(system()), "MB system ·", megabytes(footprint()), "MB app")

        // First pass. No update may claim completion before the save.
        let library = Library(root: root)
        let studio = Studio(library: library, models: models)
        studio.language = "en-US"
        var began = clock.now
        studio.bringIn(recording)
        let first = try await watch(studio, since: began, limit: .seconds(1800)) { _ in false }
        report("First pass", first)
        guard studio.issue == nil, studio.notice == nil, let meeting = studio.selected, !meeting.turns.isEmpty else {
            throw Problem(studio.issue ?? "No transcript was saved.")
        }
        let shown = first.updates.compactMap(\.progress)
        guard first.updates.contains(where: { $0.work.hasPrefix("Reading audio · ") && $0.work.hasSuffix(" of " + length) }),
              first.updates.filter({ $0.work.hasPrefix("Transcribing · ") && $0.work.hasSuffix(" of " + length) }).count > minutes / 4,
              first.updates.contains(where: { $0.work.hasPrefix("Comparing voices · ") }),
              zip(shown, shown.dropFirst()).allSatisfy({ $0 <= $1 }), shown.allSatisfy({ $0 < 1 }) else {
            throw Problem("Progress skipped a stage, went backwards or finished early.")
        }

        // Reopen from disk and compare the spoken checkpoints with the timeline.
        guard let saved = Studio(library: library, models: models).selected, saved.turns == meeting.turns,
              abs(saved.duration - Double(minutes) * 60) < 1 else { throw Problem("The saved transcript did not reopen.") }
        guard zip(saved.turns, saved.turns.dropFirst()).allSatisfy({ $0.start <= $1.start }),
              saved.turns.allSatisfy({ $0.start >= 0 && $0.end > $0.start && $0.end <= saved.duration + 0.01 }) else {
            throw Problem("Timestamps are out of order.")
        }
        var errors = [Double](), missing = [Int]()
        for minute in 1...minutes {
            let mark = try Regex("(?i)checkpoint(?: number)?,? \(minute + 100)\\b")
            let due = Double(minute - 1) * 60
            if let turn = saved.turns.first(where: { abs($0.start - due) < 30 && $0.text.contains(mark) }) {
                errors.append(abs(turn.start - due))
            } else { missing.append(minute) }
        }
        print("Checkpoints", errors.count, "of", minutes, "· largest offset", errors.max() ?? -1, "s · not recognized", missing)
        for minute in missing {
            let due = Double(minute - 1) * 60
            print("Heard at", clockText(due), saved.turns.first { $0.end > due }?.text.prefix(80) ?? "nothing")
        }
        print("Turns", saved.turns.count, "· speakers", saved.voices.count, "· last ends", clockText(saved.turns.last!.end))
        guard errors.count * 20 >= minutes * 19, errors.allSatisfy({ $0 < 3 }), !missing.contains(minutes) else {
            throw Problem("Checkpoints are missing or mistimed.")
        }
        let stamps = saved.subtitles.components(separatedBy: "\n").filter { $0.contains(" --> ") }
        let final = saved.turns.last!
        guard stamps.count == saved.turns.count, saved.transcript.contains("[\(clockText(final.start))]"),
              saved.markdown.hasSuffix(final.text) else { throw Problem("An export is incomplete.") }
        guard try digest(library.file(saved, saved.source)) == source, try digest(recording) == source else {
            throw Problem("The original recording changed.")
        }

        // Cancel a separate run partway through speech recognition. Drop the
        // derived speech copy first, so two copies never share the disk.
        let folder = library.folder(saved)
        let files = try contents(folder)
        try FileManager.default.removeItem(at: library.file(saved, "playback.caf"))
        let document = try Data(contentsOf: library.file(saved, "meeting.json"))
        let retry = Studio(library: library, models: models)
        began = clock.now
        retry.process()
        let part = try await watch(retry, since: began, limit: .seconds(1800)) {
            $0.work.hasPrefix("Transcribing") && ($0.progress ?? 0) > 0.25
        }
        report("Before cancel", part)
        let pressed = clock.now
        retry.cancel()
        guard retry.busy, !retry.canCancel, retry.work == "Stopping…", retry.progress == nil else {
            throw Problem("Stopping was not shown.")
        }
        let stop = try await watch(retry, since: pressed, limit: .seconds(30)) { _ in false }
        print("Stopped after", pressed.duration(to: clock.now), "·", retry.notice ?? "no message")
        guard retry.notice?.hasPrefix("Transcription cancelled.") == true, retry.issue == nil, stop.updates.count <= 1,
              retry.selected?.turns == saved.turns,
              try Data(contentsOf: library.file(saved, "meeting.json")) == document,
              try contents(folder) == files, try digest(library.file(saved, saved.source)) == source else {
            throw Problem("Cancelling changed saved files or looked like completion.")
        }
        for _ in 0..<4 {
            try await Task.sleep(for: .seconds(5))
            print("Memory after cancel", megabytes(system()), "MB system ·", megabytes(footprint()), "MB app")
        }
        print("LONG FILE PASSED ·", length, "· timestamps, progress, reopen, exports, cancel, original retained")
    }

    typealias Run = (updates: [Update], system: UInt64, app: UInt64)

    // Sample what the window would show until the job ends or `stop` matches.
    @MainActor static func watch(_ studio: Studio, since: ContinuousClock.Instant, limit: Duration,
                                 until stop: (Studio) -> Bool) async throws -> Run {
        var run: Run = ([], 0, 0)
        while studio.busy && !stop(studio) {
            let at = since.duration(to: .now)
            guard at < limit else { throw Problem("Timed out at " + studio.work) }
            if run.updates.last?.work != studio.work {
                run.updates.append(Update(at: at, work: studio.work, progress: studio.progress))
            }
            run.system = max(run.system, system())
            run.app = max(run.app, footprint())
            try await Task.sleep(for: .milliseconds(50))
        }
        return run
    }

    static func report(_ name: String, _ run: Run) {
        var stage = ""
        for update in run.updates {
            let label = String(update.work.prefix { $0 != "·" && $0 != "…" })
            if label != stage { print(name, "·", update.at, update.work, update.progress ?? "-") }
            stage = label
        }
        print(name, "· updates", run.updates.count, "· peak", megabytes(run.system), "MB system ·", megabytes(run.app), "MB app")
    }

    static func contents(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    static func digest(_ url: URL) throws -> SHA256.Digest {
        SHA256.hash(data: try Data(contentsOf: url, options: .alwaysMapped))
    }

    static func megabytes(_ bytes: UInt64) -> UInt64 { bytes / 1_000_000 }

    // The macOS speech service runs outside this process, so include
    // active, wired and compressed memory for the whole Mac.
    static func system() -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        return (UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * UInt64(getpagesize())
    }

    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
