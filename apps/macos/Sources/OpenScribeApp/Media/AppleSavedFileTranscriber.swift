@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Speech

/// Apple Speech's file adapter. The caller owns media authority and durable
/// transcript commits; this type never downloads assets or writes a revision.
@available(macOS 26.0, *)
enum AppleSavedFileTranscriber {
  struct Segment: Sendable {
    let start: Double
    let end: Double
    let text: String
  }

  enum Failure: Error {
    case unavailable
    case languageNotInstalled
    case invalidTiming
  }

  static func transcribe(file: URL, locale: Locale) async throws -> [Segment] {
    guard SpeechTranscriber.isAvailable else { throw Failure.unavailable }
    guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale),
      await SpeechTranscriber.installedLocales.contains(where: {
        $0.identifier(.bcp47) == supported.identifier(.bcp47)
      })
    else { throw Failure.languageNotInstalled }

    let transcriber = SpeechTranscriber(
      locale: supported, transcriptionOptions: [], reportingOptions: [],
      attributeOptions: [.audioTimeRange])
    guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
      throw Failure.languageNotInstalled
    }
    let audio = try AVAudioFile(forReading: file)
    let analyzer = SpeechAnalyzer(
      modules: [transcriber], options: .init(priority: .utility, modelRetention: .whileInUse))

    return try await withTaskCancellationHandler {
      let results = Task { () throws -> [Segment] in
        var segments: [Segment] = []
        for try await result in transcriber.results {
          let start = result.range.start.seconds
          let end = CMTimeRangeGetEnd(result.range).seconds
          guard start.isFinite, end.isFinite, start >= 0, end >= start else {
            throw Failure.invalidTiming
          }
          let text = String(result.text.characters)
          if !text.isEmpty { segments.append(Segment(start: start, end: end, text: text)) }
        }
        return segments
      }
      do {
        try Task.checkCancellation()
        try await analyzer.start(inputAudioFile: audio, finishAfterFile: true)
        let segments = try await results.value
        try Task.checkCancellation()
        return segments
      } catch {
        await analyzer.cancelAndFinishNow()
        results.cancel()
        _ = try? await results.value
        throw error
      }
    } onCancel: {
      Task { await analyzer.cancelAndFinishNow() }
    }
  }
}
