import AVFoundation

// AVAssetReader can reject an otherwise playable CAF if its final packet
// was interrupted. Read only complete frames in the app's own PCM format.
final class RecoveredAudio: AudioReading {
    let channels: Int
    let length: Int64
    var duration: Double? { Double(length) / 48_000 }
    private let file: AVAudioFile
    private let buffer: AVAudioPCMBuffer

    init(_ url: URL, mac: Bool) throws {
        let invalid = Problem("No readable recording in this track.")
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false, let bytes = info.fileSize else { throw invalid }
        let input = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        channels = Int(input.fileFormat.channelCount)
        guard input.fileFormat.sampleRate == 48000, input.fileFormat.commonFormat == .pcmFormatFloat32,
              channels == 1 || (mac && channels == 2),
              input.fileFormat.streamDescription.pointee.mBytesPerFrame == channels * 4,
              let pcm = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(MeetingMix.frames))
        else { throw invalid }

        // The CAF data size may be unknown after a crash or stale after a
        // partial write. Use the smaller of the reported and physical extents.
        var audio: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, kAudioFileCAFType, &audio) == noErr,
              let audio else { throw invalid }
        defer { AudioFileClose(audio) }
        var offset: Int64 = 0
        var size = UInt32(MemoryLayout.size(ofValue: offset))
        guard AudioFileGetProperty(audio, kAudioFilePropertyDataOffset, &size, &offset) == noErr,
              offset > 0, bytes > offset else { throw invalid }
        length = min(input.length, (Int64(bytes) - offset) / Int64(4 * channels))
        guard length > 0 else { throw invalid }
        for frame in [0, length - 1] {
            input.framePosition = frame
            try input.read(into: pcm, frameCount: 1)
            guard pcm.frameLength == 1 else { throw invalid }
        }
        input.framePosition = 0
        file = input
        buffer = pcm
    }

    func read(_ count: Int) throws -> [Float] {
        let frames = min(count / channels, Int(length - file.framePosition))
        guard frames > 0 else { return [] }
        var samples = [Float]()
        while samples.count < frames * channels {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(frames - samples.count / channels))
            guard buffer.frameLength > 0, let data = buffer.floatChannelData else {
                throw Problem("The recovered track ended early.")
            }
            samples += UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength) * channels)
        }
        return samples
    }
}
