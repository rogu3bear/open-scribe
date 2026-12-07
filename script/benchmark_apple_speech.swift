@preconcurrency import AVFoundation
import Foundation
import Speech

private struct AppleSample: Encodable {
  let text: String
  let decode_ms: Double
  let first_text_ms: Double?
}

private struct AppleRun: Encodable {
  let status: String
  let locale: String?
  let installedLocales: [String]
  let samples: [AppleSample]
  var error: String? = nil
}

private enum BenchmarkFailure: Error {
  case usage
}

@main
struct AppleSpeechBenchmark {
  private static func milliseconds(since start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
  }

  static func main() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.count >= 3, ["progressive", "final"].contains(args[0]) else {
      throw BenchmarkFailure.usage
    }
    let run: AppleRun
    if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
      run = try await analyze(args: args)
    } else {
      run = AppleRun(status: "unsupported_device", locale: nil, installedLocales: [], samples: [])
    }
    FileHandle.standardOutput.write(try JSONEncoder().encode(run))
  }

  @available(macOS 26.0, *)
  private static func analyze(args: [String]) async throws -> AppleRun {
    let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: args[1]))
    let installed = await SpeechTranscriber.installedLocales.map { $0.identifier(.bcp47) }.sorted()
    guard let locale else {
      return AppleRun(status: "unsupported_locale", locale: nil, installedLocales: installed, samples: [])
    }
    let identifier = locale.identifier(.bcp47)
    guard installed.contains(identifier) else {
      return AppleRun(status: "locale_not_installed", locale: identifier, installedLocales: installed, samples: [])
    }
    do {
      var samples: [AppleSample] = []
      for path in args.dropFirst(2) {
        samples.append(try await decode(path: path, locale: locale, progressive: args[0] == "progressive"))
      }
      return AppleRun(status: "measured", locale: identifier, installedLocales: installed, samples: samples)
    } catch {
      let failure = error as NSError
      return AppleRun(
        status: "analysis_failed", locale: identifier, installedLocales: installed, samples: [],
        error: "\(failure.domain):\(failure.code)")
    }
  }

  @available(macOS 26.0, *)
  private static func decode(path: String, locale: Locale, progressive: Bool) async throws -> AppleSample {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let transcriber = SpeechTranscriber(
      locale: locale, transcriptionOptions: [],
      reportingOptions: progressive ? [.volatileResults, .fastResults] : [],
      attributeOptions: [.audioTimeRange])
    let analyzer = SpeechAnalyzer(
      modules: [transcriber], options: .init(priority: .utility, modelRetention: .whileInUse))
    let start = DispatchTime.now()
    let results = Task {
      var settled: [(time: Double, text: String)] = []
      var first: Double?
      for try await result in transcriber.results {
        let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { continue }
        if first == nil { first = milliseconds(since: start) }
        if result.isFinal { settled.append((result.range.start.seconds, text)) }
      }
      return (settled.sorted { $0.time < $1.time }.map(\.text).joined(separator: " "), first)
    }
    do {
      try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
      let (text, first) = try await results.value
      return AppleSample(
        text: text, decode_ms: milliseconds(since: start),
        first_text_ms: first)
    } catch {
      results.cancel()
      await analyzer.cancelAndFinishNow()
      throw error
    }
  }
}
