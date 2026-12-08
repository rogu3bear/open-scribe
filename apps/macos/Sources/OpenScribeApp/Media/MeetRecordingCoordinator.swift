import AppKit
import Combine
import Foundation

@MainActor
final class MeetRecordingCoordinator {
  private let recorder: LiveMicrophoneRecordingController
  private let busy: () -> Bool
  private let showTranscript: (String) -> Void
  private let refresh: () -> Void
  private let captionsReady: () async -> Bool
  private var listener: MeetTabListener?
  private var observations: Set<AnyCancellable> = []
  private var current: MeetTabConnection?
  private var previous: RecorderCaptureSelection?
  private var starting: Task<Void, Never>?
  private var announced = false
  private var finishing = false

  init(recorder: LiveMicrophoneRecordingController, busy: @escaping () -> Bool,
    showTranscript: @escaping (String) -> Void, refresh: @escaping () -> Void,
    captionsReady: @escaping () async -> Bool = {
      guard #available(macOS 26.0, *) else { return false }
      return await LiveCaptionTranscriber.installedLocale(closestTo: .current) != nil
    }) {
    self.recorder = recorder
    self.busy = busy
    self.showTranscript = showTranscript
    self.refresh = refresh
    self.captionsReady = captionsReady
    recorder.$phase.combineLatest(recorder.$notice)
      .sink { [weak self] _, _ in Task { @MainActor in self?.stateChanged() } }
      .store(in: &observations)
  }

  func enablePairing(at root: URL) {
    let server = MeetTabListener(root: root) { [weak self] connection in
      Task { @MainActor in self?.accept(connection) }
    }
    listener = server
    server.openIfPaired()
    DistributedNotificationCenter.default().publisher(for: Notification.Name("app.open-scribe.meet.wake"))
      .sink { [weak self] _ in Task { @MainActor in self?.listener?.openIfPaired() } }
      .store(in: &observations)
  }

  func accept(_ peer: MeetTabConnection) {
    guard current == nil else {
      peer.reply("error", message: "Open Scribe already has a Meet connection.", closing: true)
      return
    }
    current = peer
    peer.listen { [weak self, weak peer] event in
      Task { @MainActor in
        guard let self, let peer, self.current === peer else { return }
        switch event {
        case .start:
          guard !self.finishing, peer.acceptsStart else { return }
          self.starting = Task { await self.start(peer) }
        case .stop: await self.end(peer)
        case .lost: await self.end(peer, problem: "The Meet audio source was interrupted.", lostTab: true)
        }
      }
    }
  }

  private func start(_ peer: MeetTabConnection) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(8))
    while recorder.isLaunchRecoveryPending(), peer.acceptsStart, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(100))
    }
    guard peer.acceptsStart, !finishing else { return }
    guard recorder.liveCaptions.isEnabled, await captionsReady() else {
      reject(peer, "Live transcription needs the live transcript setting enabled and an installed Apple speech model for your language.")
      return
    }
    guard peer.acceptsStart, !finishing else { return }
    guard recorder.canStart, !busy() else {
      reject(peer, "Open Scribe is busy. Finish the current operation and try again.")
      return
    }
    recorder.microphoneInputs?.refresh()
    if let reason = recorder.microphoneInputs?.unavailableMessage { reject(peer, reason); return }
    previous = recorder.captureSelection
    recorder.selectCaptureSource(.meet(peer))
    await recorder.start()
    guard current === peer, !finishing, peer.acceptsStart else { return }
    guard recorder.captureSelection.meetConnection === peer, let session = recorder.activeSessionId,
      recorder.phase == .starting || recorder.phase == .capturing else {
      reject(peer, recorder.errorMessage ?? "Open Scribe could not start this recording.")
      return
    }
    peer.ready()
    showTranscript(session)
    refresh()
    stateChanged()
  }

  private func stateChanged() {
    guard let peer = current, !finishing, recorder.captureSelection.meetConnection === peer else { return }
    switch recorder.phase {
    case .capturing:
      if !recorder.failedSources.isEmpty {
        Task { await end(peer, problem: "A selected audio source was lost. Check the saved audio in Open Scribe.") }
      } else if !announced {
        announced = true
        peer.reply("recording")
      }
    case .saved: finish(peer, problem: nil)
    case .failed: finish(peer, problem: recorder.errorMessage ?? "Open Scribe could not save this recording.")
    default: break
    }
  }

  private func reject(_ peer: MeetTabConnection, _ message: String) {
    guard current === peer, !finishing else { return }
    finish(peer, problem: message)
  }

  private func end(_ peer: MeetTabConnection, problem: String? = nil, lostTab: Bool = false) async {
    guard current === peer, !finishing else { return }
    finishing = true
    await starting?.value
    guard current === peer else { return }
    if lostTab, let problem, recorder.captureSelection.meetConnection === peer, recorder.canStop {
      await recorder.handleCaptureFailure(.detail(problem), code: .systemAudioUnavailable,
        source: .applicationAudio, interruptionReason: .captureFailed)
    }
    if recorder.captureSelection.meetConnection === peer, recorder.canStop {
      await recorder.stop(origin: problem == nil ? .user : .sourceStopped)
    }
    while recorder.captureSelection.meetConnection === peer && recorder.phase == .stopping {
      try? await Task.sleep(for: .milliseconds(25))
    }
    finish(peer, problem: problem ?? (recorder.phase == .failed ? recorder.errorMessage : nil))
  }

  private func finish(_ peer: MeetTabConnection, problem: String?) {
    guard current === peer else { return }
    current = nil
    starting = nil
    announced = false
    finishing = false
    if recorder.captureSelection.meetConnection === peer, let previous { recorder.selectCaptureSource(previous) }
    previous = nil
    peer.reply(problem == nil ? "stopped" : "error", message: problem, closing: true)
    refresh()
  }
}
