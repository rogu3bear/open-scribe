import AppKit
import Foundation
@preconcurrency import ScreenCaptureKit

/// A filter is an ephemeral platform capability. Its bounded identity and label
/// are journaled by Rust; a relaunch never silently restores capture authority.
struct RecorderCaptureSelection: @unchecked Sendable {
  let kind: NativeMediaSourceKind?
  let identity: String
  let name: String
  let filter: SCContentFilter?
  let processId: pid_t?
  var meetConnection: MeetTabConnection? = nil

  static func meet(_ connection: MeetTabConnection) -> Self {
    Self(kind: .applicationAudio, identity: "meet-tab:\(connection.id.uuidString)",
      name: "Google Meet tab", filter: nil, processId: nil, meetConnection: connection)
  }

  static let system = Self(
    kind: .systemAudio, identity: "authorized-system-audio",
    name: NativeCapturePolicy.current.systemAudio.displayName, filter: nil, processId: nil)
  static let microphoneOnly = Self(kind: nil, identity: "microphone-only", name: "Microphone only", filter: nil, processId: nil)

  /// The audio this selection records, as a phrase. The microphone is always
  /// included; computer audio only when a source is selected.
  var recordedAudio: String {
    guard let kind else { return "microphone" }
    return kind == .systemAudio ? "microphone + system audio" : "microphone + \(name)"
  }
}

/// The next explicit capture span, including sources retired in this session.
/// This describes eligibility; it does not authorize or start capture.
struct RecorderSourceSelectionPresentation: Equatable {
  let summary: String
  let unavailableNotice: String?
  let help: String
  let systemAudioOptionTitle: String

  init(
    selection: RecorderCaptureSelection, microphoneName: String? = nil, microphoneRetired: Bool,
    selectedAudioRetired: Bool = false
  ) {
    var names: [String] = []
    if !microphoneRetired { names.append(microphoneName ?? "Microphone") }
    if selection.kind != nil, !selectedAudioRetired { names.append(selection.name) }
    if names.isEmpty {
      summary = "No available source for resume"
    } else if names.count == 1, !microphoneRetired {
      summary = "\(names[0]) only"
    } else {
      summary = names.joined(separator: " + ")
    }

    var notices: [String] = []
    if microphoneRetired {
      notices.append("Microphone stopped earlier and remains unavailable for this recording.")
    }
    if selectedAudioRetired, selection.kind != nil {
      notices.append(
        "\(selection.name) stopped earlier and is excluded from the next recording span.")
    }
    unavailableNotice = notices.isEmpty ? nil : notices.joined(separator: " ")
    help =
      "Pause before changing sources. "
      + (unavailableNotice ?? "Microphone audio is included.")
    systemAudioOptionTitle =
      microphoneRetired
      ? "All computer audio" : "Microphone + all computer audio"
  }
}

@MainActor
final class RecorderApplicationPicker: NSObject, ObservableObject {
  @Published private(set) var applications: [SCRunningApplication] = []
  @Published private(set) var errorMessage: String?
  private var applicationListRequest = UUID()
  var onSelection: ((RecorderCaptureSelection) -> Void)?

  func choose() async {
    errorMessage = nil
    if #available(macOS 14.0, *) {
      let selectionHandler = onSelection
      SystemApplicationPickerRequest.present { [weak self] outcome in
        guard let self else { return }
        switch outcome {
        case .selected(let filter): self.accept(filter, using: selectionHandler)
        case .cancelled: break
        case .failed: self.errorMessage = "The macOS application picker could not open."
        }
      }
    } else {
      let request = UUID()
      applicationListRequest = request
      applications = []
      do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard applicationListRequest == request else { return }
        applications = content.applications
          .filter { $0.processID != ProcessInfo.processInfo.processIdentifier }
          .sorted { $0.applicationName.localizedStandardCompare($1.applicationName) == .orderedAscending }
      } catch {
        guard applicationListRequest == request else { return }
        errorMessage = "Application access is unavailable. Check Screen Recording permission."
      }
    }
  }

  func select(_ application: SCRunningApplication) async {
    let request = applicationListRequest
    guard applications.contains(where: { $0.processID == application.processID }) else { return }
    do {
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
      guard applicationListRequest == request else { return }
      guard let display = content.displays.first,
        let current = content.applications.first(where: { $0.processID == application.processID && $0.bundleIdentifier == application.bundleIdentifier })
      else { throw SystemAudioCaptureAdapterError.noDisplayAvailable }
      let filter = SCContentFilter(display: display, including: [current], exceptingWindows: [])
      applicationListRequest = UUID()
      applications = []
      onSelection?(Self.selection(filter: filter, app: current))
    } catch {
      guard applicationListRequest == request else { return }
      errorMessage = "That application is no longer available. Choose it again."
    }
  }

  private static func selection(filter: SCContentFilter, app: SCRunningApplication?) -> RecorderCaptureSelection {
    RecorderCaptureSelection(kind: .applicationAudio,
      identity: app.map { "\($0.bundleIdentifier):\($0.processID)" } ?? "system-picker:\(UUID().uuidString)",
      name: app?.applicationName ?? "Application selected in macOS", filter: filter, processId: app?.processID)
  }

  @available(macOS 14.0, *)
  private func accept(_ filter: SCContentFilter, using selectionHandler: ((RecorderCaptureSelection) -> Void)?) {
    let application: SCRunningApplication?
    if #available(macOS 15.2, *) {
      let included = filter.includedApplications
      guard included.count == 1, let selected = included.first,
        selected.bundleIdentifier != AppTelemetry.bundleIdentifier,
        selected.processID != ProcessInfo.processInfo.processIdentifier
      else {
        errorMessage = "Choose one other application to record its audio."
        return
      }
      application = selected
    } else { application = nil }
    selectionHandler?(Self.selection(filter: filter, app: application))
  }
}

@available(macOS 14.0, *)
@MainActor
private final class SystemApplicationPickerRequest: NSObject, SCContentSharingPickerObserver {
  enum Outcome { case selected(SCContentFilter), cancelled, failed }

  private static var active: SystemApplicationPickerRequest?
  private let completion: (Outcome) -> Void

  private init(completion: @escaping (Outcome) -> Void) { self.completion = completion }

  static func present(completion: @escaping (Outcome) -> Void) {
    guard active == nil else { return }
    let request = Self(completion: completion)
    active = request
    let picker = SCContentSharingPicker.shared
    var configuration = SCContentSharingPickerConfiguration()
    configuration.allowedPickerModes = [.singleApplication]
    configuration.allowsChangingSelectedContent = false
    configuration.excludedBundleIDs = [AppTelemetry.bundleIdentifier]
    picker.defaultConfiguration = configuration
    picker.add(request)
    picker.isActive = true
    picker.present()
  }

  private func finish(_ outcome: Outcome) {
    guard Self.active === self else { return }
    SCContentSharingPicker.shared.remove(self)
    Self.active = nil
    completion(outcome)
  }

  nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
    guard stream == nil else { return }
    Task { @MainActor [weak self] in self?.finish(.cancelled) }
  }

  nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
    guard stream == nil else { return }
    Task { @MainActor [weak self] in self?.finish(.selected(filter)) }
  }

  nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
    Task { @MainActor [weak self] in self?.finish(.failed) }
  }
}

extension NativeRecordingPreparationProtocol {
  func recorderAction(sessionId: String, action: NativeRecorderAction) throws -> NativeRecorderDetail {
    throw ManagedCAFWriterError.unsupportedAuthorization
  }
  func recorderDetail(sessionId: String) throws -> NativeRecorderDetail {
    throw ManagedCAFWriterError.unsupportedAuthorization
  }
}
