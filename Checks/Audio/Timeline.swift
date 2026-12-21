import AVFoundation

// Two hours of consecutive 48 kHz blocks through the actual meter and live
// mixer. Consume the bounded stream as we go. No real-time sleeping or
// unbounded sample collection. Separately check seeking on a sparse CAF.
enum TimelineCheck {
    static func run(_ root: URL) async throws {
        let start = ContinuousClock.now
        let blocks = 7200 * 20
        let size = MeetingMix.frames
        let voice = (0..<size).map { 0.06 * AudioQuality.tone(400, $0) }
        let mac = (0..<size).map { 0.08 * AudioQuality.tone(1000, $0) }
        let quiet = [Float](repeating: 0, count: size)
        let live = LiveMixer()
        live.begin(automatic: true, comparing: true)
        let timeout = Task { [end = live.blocks.continuation] in
            try await Task.sleep(for: .seconds(180))
            end.finish()
        }
        defer { timeout.cancel() }
        var meter = MicrophoneMeter()
        var stream = live.blocks.stream.makeAsyncIterator()
        var received = 0, verified = 0
        for i in 0..<blocks {
            // Alternate sources every second with a simultaneous marker
            // once per minute and in the very last block.
            let offset = i * size
            let marker = i % 1200 == 0 || i == blocks - 1
            let input = marker || i % 40 < 20 ? voice : quiet
            let other = marker || i % 40 >= 20 ? mac : quiet
            meter.add(input, gap: 0)
            live.add(input, at: offset, mac: false)
            live.add(other, at: offset, mac: true, right: other)
            if i == blocks - 1 { live.finish() }
            if i % 20 != 19 { continue }
            // Stay one second behind the producer, inside the 50-block queue.
            let through = i == blocks - 1 ? blocks : i + 1 - 20
            while received < through {
                guard let audio = await stream.next()?.samples, audio.count == 800 else { throw Problem("Short live timeline.") }
                if received % 1200 == 0 || received == blocks - 1 {
                    guard AudioQuality.amplitude(audio, 16000, 400, 0.01, 0.05) > 0.045,
                          AudioQuality.amplitude(audio, 16000, 1000, 0.01, 0.05) > 0.06 else {
                        throw Problem("Two-hour marker shifted at block \(received).")
                    }
                    verified += 1
                }
                received += 1
            }
        }
        let bytes = try JSONEncoder().encode(meter.report).count
        guard await stream.next() == nil, received == blocks, verified == 121,
              meter.report.voiceWindows == blocks/2 + 1, meter.report.missingFrames == 0,
              meter.report.clippedFrames == 0, bytes < 512 else { throw Problem("Two-hour totals mismatch.") }
        print("TWO HOURS ACCELERATED", blocks, "windows", blocks*size, "frames/side", received*800,
              "speech frames", verified, "markers", bytes, "report bytes", start.duration(to: .now))
        try sparseSeek(root, voice: voice, frames: blocks*size)
    }

    private static func sparseSeek(_ root: URL, voice: [Float], frames: Int) throws {
        let library = Library(root: root.appending(path: "long"))
        let session = Meeting(title: "Long check", source: "microphone.caf", language: "en-US")
        try FileManager.default.createDirectory(at: library.folder(session), withIntermediateDirectories: true)
        let file = library.file(session, session.source)
        // Use the native CAF writer's header and just two real blocks. Only
        // filesystems supporting sparse files can run this bounded check.
        guard try root.resourceValues(forKeys: [.volumeSupportsSparseFilesKey]).volumeSupportsSparseFiles == true
        else { throw Problem("The two-hour fixture requires sparse file support.") }
        try AudioQuality.track(file, [voice])
        let initial = try Data(contentsOf: file)
        guard let chunk = initial.range(of: Data("data".utf8)) else { throw Problem("Missing CAF data.") }
        let payload = chunk.upperBound + 12
        guard initial.count == payload + voice.count*4 else { throw Problem("Unexpected CAF layout.") }
        let writer = try FileHandle(forWritingTo: file)
        try writer.seek(toOffset: UInt64(chunk.upperBound))
        try writer.write(contentsOf: Data(repeating: 255, count: 8))
        try writer.seek(toOffset: UInt64(payload + (frames-voice.count)*4))
        try writer.write(contentsOf: initial.suffix(voice.count*4))
        try writer.close()
        let snapshot = try library.load()
        let attrs = try file.resourceValues(forKeys: [.fileAllocatedSizeKey])
        guard snapshot.meetings.first?.duration == 7200, let size = attrs.fileAllocatedSize, size < 1024*1024
        else { throw Problem("Unexpected sparse file duration or allocation.") }
        let reader = try AVAudioFile(forReading: file)
        reader.framePosition = Int64(frames-voice.count)
        let block = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(voice.count))!
        try reader.read(into: block)
        guard block.frameLength == voice.count, let channel = block.floatChannelData,
              UnsafeBufferPointer(start: channel[0], count: voice.count).elementsEqual(voice)
        else { throw Problem("Last two-hour block did not match.") }
        print("TWO HOURS SPARSE SEEK PASSED · exact final block, original allocated bytes", size)
    }
}
