@preconcurrency import AVFoundation
import Combine
import Foundation

/// One rendered line of the live draft: a recognizer hypothesis or a marked
/// gap, tagged with its capture source. Every line is "Live — not final".
struct LiveDraftLine: Equatable, Identifiable, Sendable {
  let id: String
  let source: NativeTranscriptSource
  let kind: NativeLiveDraftKind
  /// Nanoseconds since the first tapped audio of this draft.
  let offsetNanoseconds: Int64
  let text: String

  init(segment: NativeLiveDraftSegment, origin: Int64, ordinal: Int) {
    id = "\(ordinal)#\(segment.source)#\(segment.startNanoseconds)#\(segment.kind)"
    source = segment.source
    kind = segment.kind
    offsetNanoseconds = segment.startNanoseconds - origin
    text = segment.text
  }

  /// The same rule the final transcript uses: a speaker the user renamed on
  /// a track with this capture source wins; otherwise Rust's default for the
  /// source ("You" / "Others").
  static func speakerLabel(for source: NativeTranscriptSource, speakers: [NativeSessionSpeaker])
    -> String
  {
    if let named = speakers.first(where: {
      $0.namedByUser && transcriptSource(ofKind: $0.sourceKind) == source
    }) {
      return named.label
    }
    return transcriptSourceLabel(source: source)
  }

  static func transcriptSource(ofKind kind: String) -> NativeTranscriptSource? {
    switch kind {
    case "microphone": .microphone
    case "system_audio", "application_audio": .systemAudio
    default: nil
    }
  }
}

/// Converts mach host time to nanoseconds without losing precision.
enum HostClock {
  private static let timebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
  }()

  static func nanoseconds(hostTime: UInt64) -> Int64 {
    let info = timebase
    guard info.denom > 0 else { return Int64(clamping: hostTime) }
    let product = hostTime.multipliedFullWidth(by: UInt64(info.numer))
    guard product.high < UInt64(info.denom) else {
      return Int64(Double(hostTime) * Double(info.numer) / Double(info.denom))
    }
    let (quotient, _) = UInt64(info.denom).dividingFullWidth(product)
    return Int64(clamping: quotient)
  }
}

/// Swift consumer of the live-STT tap and Rust's display-only live draft.
/// It enables the tap only for a session the user asked to draft, pushes
/// copied chunks at a poll rate (never from a writer queue), runs
/// recognition on one background task, and renders Rust's ordered lines.
/// It never reaches the transcript library or any path that writes a transcript; the final
/// pass replaces everything shown here.
@MainActor
final class LiveDraftTranscriptModel: ObservableObject {
  /// Opens Rust's verified, read-only live session for the installed model.
  typealias SessionFactory = @Sendable (_ modelId: String) throws -> NativeLiveDraftSessionProtocol

  static let notFinalText = "Live — not final"
  static let preferenceKey = "liveDraftTranscriptEnabled"

  @Published private(set) var lines: [LiveDraftLine] = []
  @Published private(set) var sessionId: String?
  @Published private(set) var isActive = false
  @Published private(set) var statusText: String?
  /// Off by default: ordinary recordings copy nothing into the tap.
  @Published var isEnabled: Bool {
    didSet { defaults.set(isEnabled, forKey: Self.preferenceKey) }
  }

  private let defaults: UserDefaults
  private let sessionFactory: SessionFactory?
  private let installedModel: @MainActor () -> String?
  private let pollInterval: Duration
  private var tap: LiveAudioTap?
  private var session: NativeLiveDraftSessionProtocol?
  private var startTask: Task<Void, Never>?
  private var pollTask: Task<Void, Never>?
  private var recognizeTask: Task<Void, Never>?
  private var drainDeadline: Task<Void, Never>?
  private var phaseObservation: AnyCancellable?
  private var isDraining = false
  /// Lines from earlier spans of the same session (before a pause).
  private var archived: [LiveDraftLine] = []
  private var origin: Int64?

  init(
    sessionFactory: SessionFactory?,
    installedModel: @escaping @MainActor () -> String?,
    defaults: UserDefaults = .standard,
    pollInterval: Duration = .milliseconds(200)
  ) {
    self.sessionFactory = sessionFactory
    self.installedModel = installedModel
    self.defaults = defaults
    self.pollInterval = pollInterval
    // On by default; an explicit opt-out in defaults wins.
    isEnabled = defaults.object(forKey: Self.preferenceKey) as? Bool ?? true
  }

  /// Production wiring: Rust reverifies and loads the installed model at
  /// start, so a model installed later is picked up.
  convenience init(speech: SpeechTranscriptionModel, managedRoot: URL?) {
    let models = try? managedRoot.map { try NativeSpeechModels.open(managedRoot: $0.path) }
    var factory: SessionFactory?
    if let models {
      factory = { modelId in try models.openLiveDraft(modelId: modelId) }
    }
    self.init(sessionFactory: factory, installedModel: { speech.installedModel?.modelId })
  }

  /// Follows the recorder: drafts each capturing span of an enabled session
  /// and drains when the span ends. A new session clears the prior draft.
  func follow(_ recorder: LiveMicrophoneRecordingController) {
    phaseObservation = recorder.$phase.sink { [weak self, weak recorder] phase in
      Task { @MainActor in
        guard let self, let recorder else { return }
        switch phase {
        case .capturing:
          if let sessionId = recorder.contextBinding?.sessionId {
            self.start(tap: recorder.liveAudioTap, sessionId: sessionId)
          }
        case .pausing, .stopping, .failed, .saved:
          self.stop()
        default:
          break
        }
      }
    }
  }

  /// Loads the model off the main actor, then enables the tap for this
  /// session and begins drafting. Does nothing when the user has not opted
  /// in; says so when no verified model is installed.
  func start(tap: LiveAudioTap, sessionId: String) {
    guard !isActive, isEnabled else { return }
    if self.sessionId != sessionId {
      archived = []
      lines = []
      origin = nil
    } else {
      archived = lines
    }
    self.sessionId = sessionId
    guard let sessionFactory, let modelId = installedModel() else {
      statusText = "Live draft needs a verified local speech model."
      return
    }
    isActive = true
    statusText = "Loading the speech model for the live draft…"
    let token = DiagnosticPrivacy.token(sessionId)
    startTask = Task { [weak self] in
      let opened = await Task.detached(priority: .utility) {
        Result { try sessionFactory(modelId) }
      }.value
      guard let self else { return }
      self.startTask = nil
      guard self.isActive else { return }
      switch opened {
      case .success(let session):
        self.begin(session: session, tap: tap, token: token)
      case .failure(let error):
        self.isActive = false
        self.statusText = SpeechTranscriptionModel.describe(error)
        AppTelemetry.libraryNote(stage: "live-draft", detail: "unavailable session=\(token)")
      }
    }
  }

  private func begin(session: NativeLiveDraftSessionProtocol, tap: LiveAudioTap, token: String) {
    self.session = session
    self.tap = tap
    statusText = nil
    tap.setEnabled(true)
    AppTelemetry.libraryNote(stage: "live-draft", detail: "started session=\(token)")
    let interval = pollInterval
    pollTask = Task.detached(priority: .utility) {
      while !Task.isCancelled {
        Self.pushPending(from: tap, into: session)
        try? await Task.sleep(for: interval)
      }
    }
    recognizeTask = Task.detached(priority: .utility) { [weak self] in
      var published: UInt64 = 0
      while !Task.isCancelled {
        let ran: Bool
        do {
          ran = try session.recognizePending()
        } catch {
          if case NativeSpeechError.Cancelled = error {
          } else {
            await self?.recognitionFailed(error)
          }
          break
        }
        let snapshot = session.snapshot()
        if snapshot.revision != published {
          published = snapshot.revision
          await self?.apply(snapshot)
        }
        if !ran {
          let draining = await self?.isDraining ?? true
          if draining, session.pendingWindows() == 0 { break }
          try? await Task.sleep(for: .milliseconds(150))
        }
      }
      await self?.finished()
    }
  }

  /// Turns the tap off, closes the open windows, and lets recognition
  /// finish what is queued, within a bounded time. Lines stay visible until
  /// the final transcript replaces them or another session starts.
  func stop() {
    guard isActive, !isDraining else { return }
    tap?.setEnabled(false)
    pollTask?.cancel()
    pollTask = nil
    guard let session, let tap else {
      // Still loading the model: the start continuation sees `isActive` false.
      isActive = false
      startTask?.cancel()
      startTask = nil
      return
    }
    Self.pushPending(from: tap, into: session)
    session.finishInput()
    isDraining = true
    drainDeadline = Task { [weak self] in
      try? await Task.sleep(for: .seconds(20))
      guard let self, self.isDraining else { return }
      self.session?.cancel()
    }
  }

  private func finished() {
    recognizeTask = nil
    drainDeadline?.cancel()
    drainDeadline = nil
    isDraining = false
    isActive = false
    session = nil
    // The tap's cumulative refused/evicted frames per source, so a receipt
    // can quote the live-STT drop count from the diagnostic log.
    let droppedMicrophone = tap?.droppedFrameCount(for: .microphone) ?? 0
    let droppedSystem = tap?.droppedFrameCount(for: .systemAudio) ?? 0
    tap = nil
    if let sessionId {
      AppTelemetry.libraryNote(
        stage: "live-draft",
        detail:
          "ended session=\(DiagnosticPrivacy.token(sessionId)) lines=\(lines.count) dropped_frames_microphone=\(droppedMicrophone) dropped_frames_system=\(droppedSystem)"
      )
    }
  }

  private func recognitionFailed(_ error: Error) {
    statusText = "Live draft stopped: \(SpeechTranscriptionModel.describe(error))"
  }

  /// Replaces the current span's lines with Rust's ordered snapshot.
  func apply(_ snapshot: NativeLiveDraftSnapshot) {
    let origin = self.origin ?? snapshot.segments.first?.startNanoseconds ?? 0
    if self.origin == nil, !snapshot.segments.isEmpty { self.origin = origin }
    let fresh = snapshot.segments.enumerated().map { index, segment in
      LiveDraftLine(segment: segment, origin: origin, ordinal: archived.count + index)
    }
    lines = archived + fresh
  }

  /// Reads every pending chunk of both rings and hands copies to Rust in
  /// each source's native format. Runs on the poll task, never on a writer
  /// queue; the rings are read-and-clear, so a slow reader only loses its
  /// own oldest chunks and the counter reports them.
  nonisolated static func pushPending(
    from tap: LiveAudioTap, into session: NativeLiveDraftSessionProtocol
  ) {
    for source in LiveAudioTapSource.allCases {
      let dropped = tap.droppedFrameCount(for: source)
      for chunk in tap.readPending(from: source) {
        guard let samples = interleavedSamples(chunk.buffer) else { continue }
        session.pushAudio(
          source: source == .microphone ? .microphone : .systemAudio,
          sampleRateHz: UInt32(chunk.buffer.format.sampleRate.rounded()),
          channels: chunk.buffer.format.channelCount,
          interleaved: samples,
          hostNanoseconds: HostClock.nanoseconds(hostTime: chunk.hostTime),
          droppedFramesTotal: dropped)
      }
    }
  }

  /// Interleaved float frames in the buffer's own layout and rate.
  nonisolated static func interleavedSamples(_ buffer: AVAudioPCMBuffer) -> [Float]? {
    let frames = Int(buffer.frameLength)
    let channels = Int(buffer.format.channelCount)
    guard frames > 0, channels > 0 else { return nil }
    var output = [Float](repeating: 0, count: frames * channels)
    switch buffer.format.commonFormat {
    case .pcmFormatFloat32:
      guard let data = buffer.floatChannelData else { return nil }
      if buffer.format.isInterleaved {
        for index in 0..<(frames * channels) { output[index] = data[0][index] }
      } else {
        for channel in 0..<channels {
          let samples = data[channel]
          for frame in 0..<frames { output[frame * channels + channel] = samples[frame] }
        }
      }
    case .pcmFormatInt16:
      guard let data = buffer.int16ChannelData else { return nil }
      let scale: Float = 1 / 32_768
      if buffer.format.isInterleaved {
        for index in 0..<(frames * channels) { output[index] = Float(data[0][index]) * scale }
      } else {
        for channel in 0..<channels {
          let samples = data[channel]
          for frame in 0..<frames {
            output[frame * channels + channel] = Float(samples[frame]) * scale
          }
        }
      }
    default:
      return nil
    }
    return output
  }
}
