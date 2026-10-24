import Combine
import Foundation

enum TranscriptionHold: Equatable, Sendable {
  case pausedByUser, recordingInProgress, launchRecoveryPending, noSpeechModel
  case pressure(String)
  case unavailable(String)
  init(_ hold: NativeWorkHold) {
    switch hold {
    case .capture: self = .recordingInProgress
    case .mediaRecovery: self = .launchRecoveryPending
    case .automaticPaused: self = .pausedByUser
    case .modelAbsent: self = .noSpeechModel
    case .diskPressure:
      self = .pressure(
        "Waiting: less than \(SystemPressureReading.bytes(SystemPressureReading.minimumDiskBytesForTranscription)) is free on the library disk."
      )
    case .memoryPressure: self = .pressure("Waiting: macOS reports critical memory pressure.")
    case .thermalPressure: self = .pressure("Waiting: this Mac is too hot to add work.")
    case .modelUnverified: self = .unavailable("Waiting for speech model verification.")
    case .modelInvalid:
      self = .unavailable("The speech model needs repair. Choose a replacement file in Settings.")
    case .modelIncompatible:
      self = .unavailable("The speech model is incompatible with this engine.")
    case .automaticDisabled: self = .unavailable("Automatic transcription is off.")
    case .alreadyRunning: self = .unavailable("Waiting for the current transcription.")
    case .noAudio: self = .unavailable("No transcribable audio is available.")
    case .unknownState:
      self = .unavailable("Transcript status is unavailable; work was not started.")
    }
  }
  var text: String {
    switch self {
    case .pausedByUser: "Paused by you."
    case .recordingInProgress: "Waiting for the current recording to finish."
    case .launchRecoveryPending: "Waiting for capture-safety recovery."
    case .noSpeechModel: "Waiting for a speech model to be installed."
    case .pressure(let text), .unavailable(let text): text
    }
  }
}
struct TranscriptionQueueEntry: Equatable, Identifiable, Sendable {
  let sessionId: String
  let requestedByUser: Bool
  var id: String { sessionId }
}
enum TranscriptionOutcome: Equatable, Sendable {
  case finished(String)
  case failed(String)
  case cancelled, preempted, deferred, incomplete
}
enum TranscriptionJobState: Equatable, Sendable {
  case queued(position: Int, hold: TranscriptionHold?)
  case running
  case finished(String)
  case failed(String)
  case cancelled, preempted, deferred, incomplete
}

/// Native measurements and execution adapter. Rust persists intent and owns
/// eligibility, order, admission, and outcomes. Refreshes cannot replace a live
/// runner or reconstruct its origin from presentation flags.
@MainActor
final class TranscriptionScheduler: ObservableObject {
  typealias Runner = @MainActor (NativeTranscriptionWork) async -> NativeWorkOutcome
  /// Read-only stored run facts: one session's runs, or every running run.
  typealias RunFacts = @Sendable (String?) throws -> [NativeTranscriptionRunFacts]
  /// The one stall threshold (SPEC.md v3 T.3). A run still marked running,
  /// with no live runner and no durable progress for this long, is reported
  /// once. It is never restarted without a human Retry.
  static let TRANSCRIPTION_STALL_THRESHOLD: TimeInterval = 120
  static let automaticDefaultsKey = "OpenScribeTranscribeNewRecordingsAutomatically"
  static let pausedDefaultsKey = "OpenScribeTranscriptionPaused"
  static let declinedDefaultsKey = "OpenScribeTranscriptionDeclinedSessions"
  @Published private(set) var queue: [TranscriptionQueueEntry] = []
  @Published private(set) var runningSessionId: String?
  @Published private(set) var hold: TranscriptionHold?
  @Published private(set) var outcomes: [String: TranscriptionOutcome] = [:]
  @Published var isAutomatic: Bool {
    didSet {
      defaults.set(isAutomatic, forKey: Self.automaticDefaultsKey)
      reconsider()
    }
  }
  @Published var isPaused: Bool {
    didSet {
      defaults.set(isPaused, forKey: Self.pausedDefaultsKey)
      reconsider()
    }
  }
  var automationSuspended = false { didSet { reconsider() } }
  private let defaults: UserDefaults
  private let coordinator: NativeWorkCoordinator?
  private let runner: Runner
  private let observations: @MainActor () -> NativeWorkObservations
  private let stop: @MainActor (Bool) -> Void
  private let maintenanceWarning: @MainActor (String?) -> Void
  private var subscriptions = Set<AnyCancellable>()
  private var refreshTask: Task<Void, Never>?
  private var commandTask: Task<Void, Never>?
  private var workTask: Task<Void, Never>?
  private var maintenanceTask: Task<Void, Never>?
  private var maintenanceJob: NativeTranscriptionJob?
  private var recoveredIntent = false
  private var maintenanceComplete = false
  private var maintenanceRan = false
  private var refreshAgain = false
  // Diagnostics (OS-DIAG-1). Read-only: nothing here admits, restarts or
  // repairs work.
  private let runFacts: RunFacts?
  private let now: @MainActor () -> Date
  private let notices: DiagnosticNoticeCenter
  /// attempt_seq per run_id. There is no durable attempt counter, so this is
  /// process memory: 1 for a run first seen, +1 for each resume of it.
  private var attempts: [String: UInt64] = [:]
  private var stallsReported = Set<String>()
  private var stallRecheckTask: Task<Void, Never>?
  /// Sessions whose next runner is a human Retry of a known run.
  private var retriedRuns: [String: String] = [:]
  /// The intent last requested per session, so Retry repeats it.
  private var requestedIntents: [String: NativeTranscriptionIntent] = [:]
  private var modelUnavailableHold: TranscriptionHold?

  init(
    coordinator: NativeWorkCoordinator?, runner: @escaping Runner,
    observations: @escaping @MainActor () -> NativeWorkObservations,
    stop: @escaping @MainActor (Bool) -> Void, defaults: UserDefaults,
    maintenanceWarning: @escaping @MainActor (String?) -> Void = { _ in },
    runFacts: RunFacts? = nil, now: @escaping @MainActor () -> Date = { Date() },
    notices: DiagnosticNoticeCenter = .shared
  ) {
    self.coordinator = coordinator
    self.runner = runner
    self.observations = observations
    self.stop = stop
    self.defaults = defaults
    self.maintenanceWarning = maintenanceWarning
    if let runFacts {
      self.runFacts = runFacts
    } else if let coordinator {
      self.runFacts = { @Sendable session in
        try coordinator.transcriptionRunFacts(sessionId: session)
      }
    } else {
      self.runFacts = nil
    }
    self.now = now
    self.notices = notices
    defaults.register(defaults: [Self.automaticDefaultsKey: true, Self.pausedDefaultsKey: false])
    isAutomatic = defaults.bool(forKey: Self.automaticDefaultsKey)
    isPaused = defaults.bool(forKey: Self.pausedDefaultsKey)
    if coordinator != nil {
      notices.transcriptRetry = { [weak self] notice in self?.retry(notice) }
    }
  }
  convenience init(
    managedRoot: URL?, speech: SpeechTranscriptionModel, store: RuntimeLibraryStore,
    liveRecording: LiveMicrophoneRecordingController, recovery: RecoveredSessionController,
    pressure: SystemPressureMonitor, defaults: UserDefaults = .standard
  ) {
    self.init(
      coordinator: try? managedRoot.map { try NativeWorkCoordinator.open(managedRoot: $0.path) },
      runner: {
        await speech.process(sessionId: $0.sessionId, intent: $0.intent, admission: $0.admission)
      },
      observations: {
        NativeWorkObservations(
          automatic: true, paused: false,
          captureActive: ![.idle, .saved, .failed].contains(liveRecording.phase),
          mediaRecoveryPending: !recovery.captureSafetyComplete, model: speech.readiness,
          availableDiskBytes: pressure.reading.availableDiskBytes.map { UInt64(clamping: $0) },
          memoryCritical: pressure.reading.memoryIsCritical,
          thermalCritical: pressure.reading.thermalIsCritical)
      }, stop: { preempt in preempt ? speech.preemptForCapture() : speech.cancel() },
      defaults: defaults, maintenanceWarning: { recovery.reportTranscriptMaintenance($0) })
    store.$savedSessions.sink { [weak self] _ in Task { @MainActor in self?.reconsider() } }.store(
      in: &subscriptions)
    store.$currentSession.sink { [weak self] _ in Task { @MainActor in self?.reconsider() } }.store(
      in: &subscriptions)
    liveRecording.$phase.sink { [weak self] _ in Task { @MainActor in self?.reconsider() } }.store(
      in: &subscriptions)
    recovery.$captureSafetyComplete.sink { [weak self] _ in
      Task { @MainActor in self?.reconsider() }
    }.store(in: &subscriptions)
    pressure.$reading.sink { [weak self] _ in Task { @MainActor in self?.reconsider() } }.store(
      in: &subscriptions)
    speech.$models.sink { [weak self] _ in Task { @MainActor in self?.reconsider() } }.store(
      in: &subscriptions)
    speech.$isRefreshing.sink { [weak self] _ in Task { @MainActor in self?.reconsider() } }.store(
      in: &subscriptions)
  }
  deinit {
    refreshTask?.cancel()
    stallRecheckTask?.cancel()
    maintenanceJob?.cancel()
  }
  static func inert() -> TranscriptionScheduler {
    TranscriptionScheduler(
      coordinator: nil, runner: { _ in .deferred },
      observations: {
        NativeWorkObservations(
          automatic: false, paused: false, captureActive: false,
          mediaRecoveryPending: true, model: .absent, availableDiskBytes: nil,
          memoryCritical: false, thermalCritical: false)
      }, stop: { _ in }, defaults: UserDefaults(suiteName: "OpenScribe.Proof.Inert.\(UUID())")!)
  }
  func observe(saved: [RuntimeSessionPresentation]) { reconsider() }
  func request(sessionId: String, intent: NativeTranscriptionIntent = .resumeIncomplete) {
    requestedIntents[sessionId] = intent
    command(sessionId: sessionId, retryable: true) {
      try $0.request(sessionId: sessionId, intent: intent)
    }
  }
  func resumeReplacement(sessionId: String) {
    command(sessionId: sessionId, retryable: false) {
      try $0.resumeReplacement(sessionId: sessionId)
    }
  }
  func cancel(sessionId: String) {
    if runningSessionId == sessionId { stop(false) }
    command(sessionId: sessionId, retryable: false) { try $0.cancel(sessionId: sessionId) }
  }
  private func command(
    sessionId: String, retryable: Bool,
    _ operation: @escaping @Sendable (NativeWorkCoordinator) throws -> Void
  ) {
    guard let coordinator else { return }
    let previous = commandTask
    commandTask = Task {
      await previous?.value
      do { try await StructuredNativeIO.mutation { try operation(coordinator) } } catch {
        let text = "The transcription request could not be saved. Try again."
        hold = .unavailable(text)
        // Retry repeats a transcription request; a failed cancel or
        // replacement resume is logged but offers no Retry that would
        // start the opposite of what was asked.
        record(
          "request_save_failed", level: .error, sessionId: sessionId,
          notice: retryable ? text : nil)
      }
      reconsider()
    }
  }
  /// A human pressed Retry on a transcript notice. It asks for the same
  /// identity again (intent resumeIncomplete unless the failed request said
  /// otherwise); committed chunks are reused, never re-run.
  func retry(_ notice: DiagnosticNotice) {
    guard notice.isTranscript, notice.sessionId != "none" else { return }
    let session = notice.sessionId
    if notice.runId != "none" {
      retriedRuns[session] = notice.runId
      stallsReported.remove(notice.runId)
    }
    let intent =
      notice.code == "request_save_failed"
      ? requestedIntents[session] ?? .resumeIncomplete : .resumeIncomplete
    request(sessionId: session, intent: intent)
  }
  func state(for sessionId: String) -> TranscriptionJobState? {
    if runningSessionId == sessionId { return .running }
    if let index = queue.firstIndex(where: { $0.sessionId == sessionId }) {
      return .queued(position: index + 1, hold: index == 0 ? hold : nil)
    }
    switch outcomes[sessionId] {
    case .finished(let text): return .finished(text)
    case .failed(let text): return .failed(text)
    case .cancelled: return .cancelled
    case .preempted: return .preempted
    case .deferred: return .deferred
    case .incomplete: return .incomplete
    case nil: return nil
    }
  }
  func canPrioritize(sessionId: String) -> Bool {
    queue.contains { $0.sessionId == sessionId && !$0.requestedByUser }
  }
  func dismissOutcome(sessionId: String) { outcomes[sessionId] = nil }
  private var currentObservations: NativeWorkObservations {
    let value = observations()
    return NativeWorkObservations(
      automatic: isAutomatic && !automationSuspended, paused: isPaused,
      captureActive: value.captureActive, mediaRecoveryPending: value.mediaRecoveryPending,
      model: value.model, availableDiskBytes: value.availableDiskBytes,
      memoryCritical: value.memoryCritical, thermalCritical: value.thermalCritical)
  }
  func reconsider() {
    if currentObservations.captureActive {
      if workTask != nil { stop(true) }
      maintenanceJob?.preemptForCapture()
    }
    guard refreshTask == nil else {
      refreshAgain = true
      return
    }
    guard let coordinator else { return }
    refreshTask = Task {
      defer {
        refreshTask = nil
        if refreshAgain {
          refreshAgain = false
          reconsider()
        }
      }
      let observed = currentObservations
      guard !observed.mediaRecoveryPending else {
        hold = .launchRecoveryPending
        return
      }
      do {
        if !recoveredIntent {
          try await StructuredNativeIO.mutation { try coordinator.recoverIntent() }
          // Migrate surviving legacy opt-outs once; SQLite owns later choices.
          if let declined = defaults.stringArray(forKey: Self.declinedDefaultsKey) {
            var migrated = true
            for id in declined {
              do {
                try await StructuredNativeIO.mutation { try coordinator.cancel(sessionId: id) }
              } catch { migrated = false }
            }
            if migrated { defaults.removeObject(forKey: Self.declinedDefaultsKey) }
          }
          recoveredIntent = true
        }
        let list = try await StructuredNativeIO.read {
          try coordinator.queue(observations: observed)
        }
        queue = list.filter { $0.admission == nil }.map {
          TranscriptionQueueEntry(sessionId: $0.sessionId, requestedByUser: $0.manual)
        }
        hold = list.first(where: { $0.admission == nil })?.hold.map(TranscriptionHold.init)
        noteModelHold(hold)
        let saved = try await StructuredNativeIO.read { try coordinator.outcomes() }
        outcomes = Dictionary(
          uniqueKeysWithValues: saved.map { ($0.sessionId, Self.presentation($0.outcome)) })
        await detectStalls()
        guard workTask == nil, maintenanceTask == nil, !Task.isCancelled else { return }
        let latest = currentObservations
        if let admitted = try await StructuredNativeIO.mutation({
          try coordinator.admit(observations: latest)
        }) {
          start(admitted, coordinator: coordinator)
        } else if !maintenanceComplete && !automationSuspended {
          startMaintenance(coordinator)
        }
      } catch {
        hold = .unavailable(
          "The transcript queue is unavailable. Recorded audio remains in the library.")
      }
    }
  }
  private func startMaintenance(_ coordinator: NativeWorkCoordinator) {
    let job = NativeTranscriptionJob()
    let observed = currentObservations
    maintenanceJob = job
    maintenanceTask = Task {
      // Launch reaping happens inside maintenance; the runs that were
      // running before it and are not after it are the reaped ones.
      let running = await facts(nil)
      defer { maintenanceRan = true }
      do {
        let outcome = try await StructuredNativeIO.mutation {
          try coordinator.maintainRetained(job: job, observations: observed)
        }
        await recordReaped(running)
        maintenanceComplete = outcome == .completed
        maintenanceWarning(nil)
      } catch {
        maintenanceComplete = true
        maintenanceWarning(
          "Transcript maintenance could not finish. Recovered audio remains available; retry transcription when ready."
        )
      }
      maintenanceJob = nil
      maintenanceTask = nil
      if maintenanceComplete { reconsider() }
    }
  }
  private func start(_ entry: NativeTranscriptionWork, coordinator: NativeWorkCoordinator) {
    guard let token = entry.admission else { return }
    runningSessionId = entry.sessionId
    queue.removeAll { $0.sessionId == entry.sessionId }
    let startedAt = now()
    workTask = Task {
      let outcome = await runner(entry)
      await recordOutcome(outcome, sessionId: entry.sessionId, startedAt: startedAt)
      do {
        try await StructuredNativeIO.mutation {
          try coordinator.finish(admission: token, outcome: outcome)
        }
      } catch {
        hold = .unavailable(
          "Completion could not be saved. The next library recovery will reconcile durable work.")
      }
      outcomes[entry.sessionId] = Self.presentation(outcome)
      runningSessionId = nil
      workTask = nil
      reconsider()
    }
  }
  private static func presentation(_ outcome: NativeWorkOutcome) -> TranscriptionOutcome {
    switch outcome {
    case .completed: .finished("Transcript ready.")
    case .userCancelled: .cancelled
    case .capturePreempted: .preempted
    case .failed: .failed("Transcription did not finish. The recorded audio is unchanged.")
    case .deferred: .deferred
    case .incomplete: .incomplete
    }
  }
  func summaryText(titles: [String: String], progress: Double?) -> String? {
    if let runningSessionId {
      let text = "Transcribing “\(titles[runningSessionId] ?? "a conversation")”"
      return progress.map { "\(text), \(Int(($0 * 100).rounded()))%" } ?? text
    }
    if !queue.isEmpty {
      return "\(queue.count) conversation\(queue.count == 1 ? "" : "s") waiting for a transcript"
        + (hold.map { ". \($0.text)" } ?? "")
    }
    if automationSuspended { return nil }
    if isPaused { return "Automatic transcription paused" }
    if !isAutomatic { return "Automatic transcription off" }
    return hold?.text
  }
}

// MARK: - Diagnostics (OS-DIAG-1)

extension TranscriptionScheduler {
  private func facts(_ sessionId: String?) async -> [NativeTranscriptionRunFacts] {
    guard let runFacts else { return [] }
    return (try? await StructuredNativeIO.read { try runFacts(sessionId) }) ?? []
  }

  private static func milliseconds(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
  }

  /// One transcript-lane entry, plus its notice when `notice` carries text
  /// and the code's policy raises one.
  @discardableResult
  private func record(
    _ code: String, level: DiagnosticEntry.Level, sessionId: String,
    run: NativeTranscriptionRunFacts? = nil, cause: String? = nil,
    extra: [DiagnosticField] = [], notice: String? = nil
  ) -> DiagnosticNotice? {
    let runId = run?.runId ?? "none"
    var context: [DiagnosticField] = []
    if let run {
      context = [
        DiagnosticField("track_id", run.trackId),
        DiagnosticField("chunks_done", String(run.chunksDone)),
        DiagnosticField("chunks_total", String(run.chunksTotal)),
        DiagnosticField("model_id", run.modelId),
      ]
    }
    AppTelemetry.diagnostic(
      DiagnosticEntry(
        lane: .transcript, level: level, code: code, sessionId: sessionId, runId: runId,
        attemptSeq: attempts[runId] ?? 1, cause: cause, context: context + extra))
    guard let notice else { return nil }
    return notices.raise(code: code, sessionId: sessionId, runId: runId, message: notice)
  }

  /// Notice text for a stored failure class: the existing plain-words reason.
  private static func failureNotice(_ failureClass: String) -> String {
    RuntimeTranscriptPresentation.failureText(failureClass)
  }

  /// Names what the runner just did from stored run facts. Runs whose last
  /// durable progress is at or after the runner started were touched by it.
  func recordOutcome(_ outcome: NativeWorkOutcome, sessionId: String, startedAt: Date) async {
    let startedMs = Self.milliseconds(startedAt) - 1
    let all = await facts(sessionId)
    let retried = retriedRuns.removeValue(forKey: sessionId)
    let touched = all.filter { $0.updatedAtMs >= startedMs || $0.runId == retried }
    let superseded = touched.filter { $0.failureClass == "superseded" }
    let ended = touched.filter { $0.failureClass != "superseded" }
    for run in ended {
      if run.createdAtMs >= startedMs {
        attempts[run.runId] = 1
        record("run_started", level: .info, sessionId: sessionId, run: run)
      } else {
        attempts[run.runId] = (attempts[run.runId] ?? 1) + 1
        record("run_resumed", level: .info, sessionId: sessionId, run: run)
      }
    }
    for run in superseded {
      record("superseded", level: .info, sessionId: sessionId, run: run, cause: "superseded")
    }
    switch outcome {
    case .completed:
      for run in ended where run.state == "complete" {
        record("run_finished", level: .info, sessionId: sessionId, run: run)
      }
      resolveTranscriptNotices(sessionId: sessionId)
    case .failed:
      let failed = ended.filter { $0.state == "failed" }
      // Still running after a failed runner: the failed-attempt write was
      // lost. Finalize only loses it after a SQLite or I/O refusal, so the
      // primary cause is storage_error.
      let lost = ended.filter { $0.state == "running" }
      for run in failed {
        let failureClass = run.failureClass ?? "status_unknown"
        record("run_failed", level: .info, sessionId: sessionId, run: run, cause: failureClass)
        record(
          failureClass, level: .error, sessionId: sessionId, run: run, cause: failureClass,
          notice: Self.failureNotice(failureClass))
      }
      for run in lost {
        record(
          "fail_write_failed", level: .error, sessionId: sessionId, run: run,
          cause: "storage_error", notice: DiagnosticNoticeCopy.exportLabel)
      }
      if failed.isEmpty && lost.isEmpty {
        record(
          "status_unknown", level: .error, sessionId: sessionId,
          notice: DiagnosticNoticeCopy.exportLabel)
      }
    case .capturePreempted:
      record(
        "capture_preempted", level: .info, sessionId: sessionId, run: ended.last,
        cause: "capture_preempted", notice: DiagnosticNoticeCopy.capturePreempted)
    case .userCancelled:
      record("cancelled", level: .info, sessionId: sessionId, run: ended.last, cause: "cancelled")
    case .deferred, .incomplete:
      break
    }
  }

  private func resolveTranscriptNotices(sessionId: String) {
    let codes = Set(
      notices.notices.filter { $0.isTranscript && $0.sessionId == sessionId.lowercased() }.map(
        \.code))
    for code in codes { notices.resolveByState(code: code, sessionId: sessionId) }
  }

  /// Launch reaping runs inside maintenance. A run that was running before
  /// it and is failed `orphaned` (or cancelled for a declined session) after
  /// it was reaped; complete-chunk runs finalize instead.
  func recordReaped(_ before: [NativeTranscriptionRunFacts]) async {
    var reaped: UInt64 = 0
    for session in Set(before.map(\.sessionId)).sorted() {
      let after = await facts(session)
      for run in before where run.sessionId == session {
        guard let ended = after.first(where: { $0.runId == run.runId }), ended.state != "running"
        else { continue }
        let failureClass = ended.failureClass
        switch (ended.state, failureClass) {
        case ("failed", "orphaned"?), ("cancelled", "cancelled"?):
          reaped += 1
          record(
            "run_reaped", level: .info, sessionId: session, run: ended, cause: failureClass)
          if failureClass == "orphaned" {
            record(
              "orphaned", level: .error, sessionId: session, run: ended, cause: "orphaned",
              notice: Self.failureNotice("orphaned"))
          }
        case ("complete", _):
          record("run_finished", level: .info, sessionId: session, run: ended)
        case ("failed", let failureClass?):
          record("run_failed", level: .info, sessionId: session, run: ended, cause: failureClass)
          record(
            failureClass, level: .error, sessionId: session, run: ended, cause: failureClass,
            notice: Self.failureNotice(failureClass))
        default:
          break
        }
      }
    }
    if reaped > 0 {
      record(
        "orphans_reaped", level: .info, sessionId: "none",
        extra: [DiagnosticField("count", String(reaped))])
    }
  }

  /// Read-only stall check. Stalled: still running, no live runner for its
  /// session, and no durable progress for TRANSCRIPTION_STALL_THRESHOLD.
  /// Logged and raised once per run; never restarted here.
  func detectStalls() async {
    guard maintenanceRan, maintenanceTask == nil, runFacts != nil else { return }
    let running = await facts(nil)
    let nowMs = Self.milliseconds(now())
    let thresholdMs = Int64(Self.TRANSCRIPTION_STALL_THRESHOLD * 1000)
    var soonest: Int64?
    for run in running where run.sessionId != runningSessionId {
      let age = nowMs - run.updatedAtMs
      if age >= thresholdMs {
        guard stallsReported.insert(run.runId).inserted else { continue }
        record(
          "transcription_stalled", level: .error, sessionId: run.sessionId, run: run,
          extra: [DiagnosticField("milliseconds", String(max(age, 0)))],
          notice: DiagnosticNoticeCopy.transcriptionStalled)
      } else {
        soonest = min(soonest ?? .max, thresholdMs - age)
      }
    }
    let live = Set(running.map(\.runId))
    let settled = notices.notices.filter {
      $0.code == "transcription_stalled" && !live.contains($0.runId)
    }
    for notice in settled {
      notices.resolveByState(code: notice.code, sessionId: notice.sessionId)
    }
    if let soonest, stallRecheckTask == nil {
      stallRecheckTask = Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(soonest + 50))
        guard !Task.isCancelled else { return }
        self?.stallRecheckTask = nil
        self?.reconsider()
      }
    }
  }

  /// model_unavailable is raised once while the speech model is missing,
  /// invalid or incompatible for queued work, and resolves when it is not.
  /// It never downloads or installs anything.
  func noteModelHold(_ hold: TranscriptionHold?) {
    let missing: Bool
    switch hold {
    case .noSpeechModel?: missing = true
    case .unavailable(let text)?:
      missing =
        text == TranscriptionHold(.modelInvalid).text
        || text == TranscriptionHold(.modelIncompatible).text
    default: missing = false
    }
    if missing, let hold {
      guard modelUnavailableHold != hold else { return }
      modelUnavailableHold = hold
      record(
        "model_unavailable", level: .error, sessionId: "none", cause: "model_unavailable",
        notice: hold.text)
    } else if modelUnavailableHold != nil {
      modelUnavailableHold = nil
      notices.resolveByState(code: "model_unavailable")
    }
  }
}
