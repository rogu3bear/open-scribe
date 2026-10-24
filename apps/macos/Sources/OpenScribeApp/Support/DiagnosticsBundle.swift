import CoreGraphics
import CryptoKit
import Foundation
import OSLog
import SwiftUI
import UniformTypeIdentifiers

/// The exported diagnostics zip (SPEC.md v3 §3). No audio, no transcript text,
/// no titles, no marker labels, no paths. Every member is rebuilt from closed
/// values or passes `DiagnosticPrivacy` again before it is written.
enum DiagnosticsBundle {
  struct SessionEvidence: Equatable, Sendable {
    struct Event: Equatable, Sendable {
      let kind: String
      let sessionNanoseconds: Int64
    }
    struct Segment: Equatable, Sendable {
      let trackId: String
      let segmentId: String
      let sequence: UInt64
      let sampleCount: UInt64
      let channels: UInt16
      let gapNanoseconds: Int64
    }
    let sessionId: String
    let lifecycle: String
    let storageLevel: String
    let events: [Event]
    let segments: [Segment]
  }

  struct Recovery: Equatable, Sendable {
    let captureSafetyComplete: Bool
    let playable: Int
    let findings: [(sessionId: String, disposition: String)]

    static func == (lhs: Recovery, rhs: Recovery) -> Bool {
      lhs.captureSafetyComplete == rhs.captureSafetyComplete && lhs.playable == rhs.playable
        && lhs.findings.map(\.sessionId) == rhs.findings.map(\.sessionId)
        && lhs.findings.map(\.disposition) == rhs.findings.map(\.disposition)
    }
  }

  struct Input {
    var report: String
    var sinkDirectory: URL?
    var sinkDropped: UInt64
    var unifiedLog: () throws -> [[String: Any]]
    var recovery: Recovery
    var sessions: [String]
    var sessionEvidence: ((String) throws -> SessionEvidence)?
    var targetSHA: String
    var version: String
  }

  struct Output {
    let data: Data
    let members: [String]
    let errors: [String]
  }

  static let maximumUnifiedLogEntries = 5_000
  static let sourceRevisionKey = "OpenScribeSourceRevision"

  /// The git HEAD the build phase stamped into Info.plist, or `unknown` when
  /// the key is missing, unexpanded or not a full commit id.
  static func sourceRevision(_ info: [String: Any]?) -> String {
    guard let value = info?[sourceRevisionKey] as? String,
      value.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil
    else { return "unknown" }
    return value
  }

  static func make(_ input: Input) -> Output {
    var members: [(String, Data)] = []
    var errors: [String] = []

    members.append(("report.txt", Data(revalidatedReport(input.report).utf8)))

    for index in 0..<DiagnosticFileSink.fileCount {
      guard
        let url = input.sinkDirectory?.appendingPathComponent(
          "diagnostics-\(index).jsonl", isDirectory: false),
        FileManager.default.fileExists(atPath: url.path)
      else { continue }
      do {
        let data = try Data(contentsOf: url)
        members.append(("diagnostics-\(index).jsonl", revalidatedJSONLines(data)))
      } catch {
        errors.append("diagnostics-\(index).jsonl:\(DiagnosticCause.token(error))")
      }
    }
    if input.sinkDirectory == nil { errors.append("diagnostics-jsonl:unavailable") }

    do {
      let entries = try input.unifiedLog().map(revalidatedLogEntry)
      members.append(("unified-log.jsonl", jsonLines(entries)))
    } catch {
      errors.append("unified-log.jsonl:\(DiagnosticCause.token(error))")
    }

    members.append(("recovery.json", json(recoveryObject(input.recovery))))

    var sessions: [[String: Any]] = []
    if let evidence = input.sessionEvidence {
      for sessionId in input.sessions {
        do {
          sessions.append(sessionObject(try evidence(sessionId)))
        } catch {
          errors.append(
            "sessions.json:\(DiagnosticPrivacy.session(sessionId)):\(DiagnosticCause.token(error))")
        }
      }
    } else if !input.sessions.isEmpty {
      errors.append("sessions.json:unavailable")
    }
    members.append(("sessions.json", json(["sessions": sessions])))

    if input.targetSHA == "unknown" { errors.append("target_sha:unavailable") }
    let manifest: [String: Any] = [
      "members": members.map { name, data in
        ["name": name, "sha256": sha256(data), "bytes": data.count] as [String: Any]
      },
      "target_sha": input.targetSHA == "unknown"
        ? "unknown"
        : DiagnosticPrivacy.metadataToken(input.targetSHA, pattern: "^[0-9a-f]{7,40}$"),
      "version": DiagnosticPrivacy.token(input.version),
      "sink_dropped": input.sinkDropped,
      "export_errors": errors,
    ]
    members.append(("manifest.json", json(manifest)))
    return Output(
      data: StoredZip.archive(members), members: members.map(\.0), errors: errors)
  }

  // MARK: Members

  static func revalidatedReport(_ text: String) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
      DiagnosticPrivacy.isPrivate(String(line)) && !line.isEmpty
        ? line.split(separator: " ").map {
          DiagnosticPrivacy.isPrivate(String($0)) ? "redacted" : String($0)
        }.joined(separator: " ")
        : String(line)
    }.joined(separator: "\n")
  }

  /// Each sink line is parsed and every field sanitized again: a known key
  /// with a value that would change keeps the key with `redacted`, an unknown
  /// key is dropped, and an unreadable line is dropped.
  static func revalidatedJSONLines(_ data: Data) -> Data {
    var objects: [[String: Any]] = []
    for line in data.split(separator: 0x0A) {
      guard
        let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
      else { continue }
      var safe: [String: Any] = [:]
      for (key, value) in object {
        if key == "ts", let text = value as? String,
          DiagnosticPrivacy.metadataToken(
            text, pattern: "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z$") == text
        {
          safe[key] = text
          continue
        }
        let fragment = "\(key)=\(scalar(value))"
        let checked = DiagnosticPrivacy.sanitize(category: "CaptureProof", message: fragment).message
        if checked == fragment {
          safe[key] = value
        } else if checked == "\(key)=redacted" {
          safe[key] = "redacted"
        }
      }
      objects.append(safe)
    }
    return jsonLines(objects)
  }

  static func revalidatedLogEntry(_ entry: [String: Any]) -> [String: Any] {
    let safe = DiagnosticPrivacy.sanitize(
      category: entry["category"] as? String ?? "redacted",
      message: entry["message"] as? String ?? "")
    let ts = entry["ts"] as? String ?? ""
    return [
      "ts": DiagnosticPrivacy.metadataToken(
        ts, pattern: "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(Z|[+-][0-9:]+)$"),
      "category": safe.category,
      "level": DiagnosticPrivacy.token(entry["level"] as? String ?? ""),
      "message": safe.message,
    ]
  }

  static func recoveryObject(_ recovery: Recovery) -> [String: Any] {
    [
      "capture_safety_complete": recovery.captureSafetyComplete,
      "playable": recovery.playable,
      "findings": recovery.findings.map {
        [
          "session_id": DiagnosticPrivacy.session($0.sessionId),
          "disposition": DiagnosticPrivacy.token($0.disposition),
        ]
      },
    ]
  }

  /// Marker labels and media paths are not copied: the evidence type has no
  /// field for them.
  static func sessionObject(_ evidence: SessionEvidence) -> [String: Any] {
    [
      "session_id": DiagnosticPrivacy.session(evidence.sessionId),
      "lifecycle": DiagnosticPrivacy.token(evidence.lifecycle),
      "storage_level": DiagnosticPrivacy.token(evidence.storageLevel),
      "events": evidence.events.map {
        ["kind": DiagnosticPrivacy.token($0.kind), "session_nanoseconds": $0.sessionNanoseconds]
          as [String: Any]
      },
      "segments": evidence.segments.map {
        [
          "track_id": DiagnosticPrivacy.token($0.trackId),
          "segment_id": DiagnosticPrivacy.token($0.segmentId),
          "sequence": $0.sequence,
          "sample_count": $0.sampleCount,
          "channels": $0.channels,
          "gap_nanoseconds": $0.gapNanoseconds,
        ] as [String: Any]
      },
    ]
  }

  /// This process's unified log for the app subsystem. Earlier processes are
  /// covered by the JSONL sink; `.system` scope needs entitlements.
  static func currentProcessUnifiedLog(subsystem: String) throws -> [[String: Any]] {
    let store = try OSLogStore(scope: .currentProcessIdentifier)
    let entries = try store.getEntries(
      matching: NSPredicate(format: "subsystem == %@", subsystem))
    var objects: [[String: Any]] = []
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    for case let entry as OSLogEntryLog in entries {
      let safe = DiagnosticPrivacy.sanitize(
        category: entry.category, message: entry.composedMessage)
      objects.append([
        "ts": formatter.string(from: entry.date), "category": safe.category,
        "level": levelName(entry.level), "message": safe.message,
      ])
    }
    return Array(objects.suffix(maximumUnifiedLogEntries))
  }

  private static func levelName(_ level: OSLogEntryLog.Level) -> String {
    switch level {
    case .debug: "debug"
    case .info: "info"
    case .notice: "notice"
    case .error: "error"
    case .fault: "fault"
    default: "undefined"
    }
  }

  // MARK: Encoding

  private static func scalar(_ value: Any) -> String {
    if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
      return number.boolValue ? "true" : "false"
    }
    return "\(value)"
  }

  static func json(_ object: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]))
      ?? Data("{}".utf8)
  }

  static func jsonLines(_ objects: [[String: Any]]) -> Data {
    var data = Data()
    for object in objects {
      guard let line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
      else { continue }
      data.append(line)
      data.append(0x0A)
    }
    return data
  }

  static func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}

/// A stored (uncompressed) zip with CRC-32, readable by Archive Utility,
/// `ditto` and `unzip`.
enum StoredZip {
  static func archive(_ members: [(String, Data)]) -> Data {
    var output = Data()
    var central = Data()
    for (name, data) in members {
      let nameBytes = Data(name.utf8)
      let crc = crc32(data)
      let offset = UInt32(output.count)
      output.append(le32(0x0403_4b50))
      output.append(le16(20))
      output.append(le16(0x0800))
      output.append(le16(0))
      output.append(le16(0))
      output.append(le16(0x21))
      output.append(le32(crc))
      output.append(le32(UInt32(data.count)))
      output.append(le32(UInt32(data.count)))
      output.append(le16(UInt16(nameBytes.count)))
      output.append(le16(0))
      output.append(nameBytes)
      output.append(data)

      central.append(le32(0x0201_4b50))
      central.append(le16(20))
      central.append(le16(20))
      central.append(le16(0x0800))
      central.append(le16(0))
      central.append(le16(0))
      central.append(le16(0x21))
      central.append(le32(crc))
      central.append(le32(UInt32(data.count)))
      central.append(le32(UInt32(data.count)))
      central.append(le16(UInt16(nameBytes.count)))
      central.append(le16(0))
      central.append(le16(0))
      central.append(le16(0))
      central.append(le16(0))
      central.append(le32(0o100644 << 16))
      central.append(le32(offset))
      central.append(nameBytes)
    }
    let centralOffset = UInt32(output.count)
    output.append(central)
    output.append(le32(0x0605_4b50))
    output.append(le16(0))
    output.append(le16(0))
    output.append(le16(UInt16(members.count)))
    output.append(le16(UInt16(members.count)))
    output.append(le32(UInt32(central.count)))
    output.append(le32(centralOffset))
    output.append(le16(0))
    return output
  }

  private static let table: [UInt32] = (0..<256).map { index in
    var value = UInt32(index)
    for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
    return value
  }

  static func crc32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
    return crc ^ 0xFFFF_FFFF
  }

  private static func le16(_ value: UInt16) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
  }

  private static func le32(_ value: UInt32) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
  }
}

struct DiagnosticsBundleDocument: FileDocument {
  static var readableContentTypes: [UTType] { [.zip] }
  var data: Data

  init(data: Data) { self.data = data }

  init(configuration: ReadConfiguration) throws {
    data = configuration.file.regularFileContents ?? Data()
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }
}

enum DiagnosticsExport {
  /// A failed save is logged and raises the ruled notice; cancelling is not a
  /// failure.
  @MainActor
  @discardableResult
  static func recordResult(
    _ result: Result<URL, Error>, center: DiagnosticNoticeCenter = .shared
  ) -> Bool {
    guard case .failure(let error) = result else { return true }
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
      return true
    }
    AppTelemetry.commandInvoked("export-diagnostics-failed")
    _ = AppTelemetry.diagnostic(
      DiagnosticEntry(
        lane: .capture, level: .error, code: "diagnostics_export_failed",
        cause: DiagnosticCause.token(error)))
    center.raise(
      code: "diagnostics_export_failed", sessionId: "none", runId: "none",
      message: DiagnosticNoticeCopy.exportFailed)
    return false
  }
}

/// Builds the bundle from the app's live objects, for Settings and for the
/// banner's Export Diagnostics… action alike.
@MainActor
enum DiagnosticsSnapshot {
  static func bundle(
    product: String, speech: SpeechTranscriptionModel, library: RuntimeLibraryStore,
    recovery: RecoveredSessionController, signature: String
  ) -> DiagnosticsBundle.Output {
    let sink = DiagnosticJournal.shared.attachedSink
    sink?.flush()
    let sessions = [library.currentSession].compactMap { $0 } + library.savedSessions
    return DiagnosticsBundle.make(
      DiagnosticsBundle.Input(
        report: report(
          product: product, speech: speech, sessions: sessions, recovery: recovery,
          signature: signature),
        sinkDirectory: sink?.directory,
        sinkDropped: sink?.droppedCount ?? 0,
        unifiedLog: {
          try DiagnosticsBundle.currentProcessUnifiedLog(
            subsystem: Bundle.main.bundleIdentifier ?? "app.open-scribe.dev")
        },
        recovery: DiagnosticsBundle.Recovery(
          captureSafetyComplete: recovery.captureSafetyComplete,
          playable: recovery.sessions.count,
          findings: recovery.recoveryFindings.map {
            ($0.sessionId, String(describing: $0.disposition))
          }),
        sessions: sessions.map(\.sessionId),
        sessionEvidence: library.sessionEvidence,
        targetSHA: DiagnosticsBundle.sourceRevision(Bundle.main.infoDictionary),
        version: version))
  }

  static func report(
    product: String, speech: SpeechTranscriptionModel, sessions: [RuntimeSessionPresentation],
    recovery: RecoveredSessionController, signature: String
  ) -> String {
    DiagnosticsReport.text(
      product: product,
      version: version,
      build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
      operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
      architecture: architecture,
      bundleIdentifier: Bundle.main.bundleIdentifier ?? "app.open-scribe.dev",
      microphone: AVFoundationMicrophonePermissionAuthority().currentState.rawValue,
      screenCapture: CGPreflightScreenCaptureAccess() ? "authorized" : "not_authorized",
      signature: signature,
      recoveryPhase: recovery.phase.diagnosticName,
      recoveredCount: recovery.sessions.count,
      sessions: sessions.map {
        DiagnosticsReport.SessionLine(
          sessionId: $0.sessionId,
          lifecycle: $0.lifecycle,
          health: $0.health,
          recovered: $0.recovered,
          journalDurable: $0.journalDurable,
          mediaFilesOpen: $0.mediaFilesOpen
        )
      },
      models: speech.models.map {
        DiagnosticsReport.ModelLine(
          modelId: $0.modelId, fileName: $0.fileName, installed: $0.installed)
      },
      events: DiagnosticJournal.shared.recent()
    )
  }

  private static var version: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
  }

  private static var architecture: String {
    #if arch(arm64)
      "arm64"
    #elseif arch(x86_64)
      "x86_64"
    #else
      "unknown"
    #endif
  }
}

/// The banner's Export Diagnostics… action. The app registers the builder at
/// launch; the main window presents the save panel.
@MainActor
final class DiagnosticsExporter: ObservableObject {
  static let shared = DiagnosticsExporter()

  @Published var isPresented = false
  @Published private(set) var document = DiagnosticsBundleDocument(data: Data())
  var makeBundle: ((String) -> DiagnosticsBundle.Output)?

  func request() {
    guard let makeBundle else { return }
    Task { @MainActor in
      let signature = await Task.detached(priority: .utility) {
        DiagnosticsSignature.current()
      }.value
      document = DiagnosticsBundleDocument(data: makeBundle(signature).data)
      isPresented = true
    }
  }
}
